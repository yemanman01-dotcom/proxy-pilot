#!/usr/bin/env bash
set +x
set -Eeuo pipefail
umask 077

stop() { printf 'STOP %s\n' "$*" >&2; exit 1; }
ask() {
    local input
    printf '%s ' "$1" >&2
    IFS= read -r input || stop '输入中断，可重跑安装器'
    printf '%s' "${input:-${2:-}}"
}
confirm() { [[ $(ask "$1 输入 yes 确认：") == yes ]] || stop '未确认，已停止'; }
image_ref() {
    local repo=$1 tag digest hub
    tag=$(ask "$repo 镜像标签 [latest]：" latest)
    [[ $tag =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]] || stop '镜像标签格式无效'
    if ! digest=$(docker buildx imagetools inspect "$repo:$tag" 2>/dev/null | awk '$1=="Digest:" && !seen++ {print $2}'); then
        printf 'Buildx 查询失败，改用 Docker Hub 核对 %s:%s 的摘要。\n' "$repo" "$tag" >&2
        hub=$repo
        if [[ $repo == caddy ]]; then hub=library/caddy; fi
        digest=$(curl -qfsS --proto '=https' --connect-timeout 10 --max-time 30 \
            "https://hub.docker.com/v2/repositories/$hub/tags/$tag" |
            jq -er --arg tag "$tag" 'select(.name == $tag) | .digest') || stop "无法查询 $repo:$tag，请检查标签和网络"
    fi
    [[ $digest =~ ^sha256:[a-f0-9]{64}$ && ! $digest =~ ^sha256:0+$ ]] || stop '无法解析镜像摘要'
    printf '%s@%s' "$repo" "$digest"
}
plan() {
    local value ip zone panel sub proxy email ssh loop sui caddy candidate
    ip=$(ask 'VPS 公网 IPv4（须在本机网卡上）：')
    zone=$(ask 'DNS 根域名：')
    [[ -n $zone && $zone != example.com ]] || stop '请填写实际域名'
    panel=$(ask "面板域名 [panel.$zone]：" "panel.$zone")
    sub=$(ask "订阅域名 [sub.$zone]：" "sub.$zone")
    proxy=$(ask "代理域名 [proxy.$zone]：" "proxy.$zone")
    email=$(ask '证书联系邮箱：')
    ssh=$(ask '当前 SSH 端口 [22]（仅用于隧道提示）：' 22)
    loop=$(ask '面板本机回环端口 [2095]：' 2095)
    for value in "$ssh" "$loop"; do
        [[ $value =~ ^[1-9][0-9]{0,4}$ && $value -le 65535 ]] || stop '端口格式无效'
    done
    [[ $ssh != "$loop" && $ssh != 8443 && $ssh != 80 && $ssh != 443 && $ssh != 2096 ]] || stop 'SSH 端口冲突'
    candidate=$(mktemp "$base/.plan-XXXXXX")
    jq --arg ip "$ip" --arg zone "$zone" --arg panel "$panel" --arg sub "$sub" --arg proxy "$proxy" \
        --arg email "$email" --argjson ssh "$ssh" --argjson loop "$loop" '
        .host.public_ipv4=$ip | .host.ssh_port=$ssh |
        .domains={zone:$zone,panel:$panel,subscription:$sub,proxy:$proxy} |
        .acme.email=$email | .acme.challenge="http-01" | .ports.panel_loopback=$loop | .ports.proxy_tcp=8443 | del(.ports.proxy_range)' \
        "$base/deployment.json" >"$candidate"
    "$cli" --config "$candidate" validate
    sui=$(image_ref alireza7/s-ui)
    caddy=$(image_ref caddy)
    jq --arg sui "$sui" --arg caddy "$caddy" '.images={sui:$sui,caddy:$caddy}' "$candidate" >"$candidate.ready"
    "$cli" --config "$candidate.ready" validate
    jq '{host,domains,ports,images}' "$candidate.ready"
    printf '请核对云安全组与主机防火墙：保留 SSH %s，放行 TCP 80、443、8443。不要开放面板和订阅内部端口。\n' "$ssh"
    confirm '确认以上规划并开始部署？'
    ln "$candidate.ready" "$profile"
    unlink "$candidate.ready"
    unlink "$candidate"
}
stage() { "$cli" --config "$profile" install --phase "$@"; }
panel_stage() {
    # Use the verified CLI for diagnostics even if prepare installed an older runtime.
    printf '正在启动 S-UI 面板（使用已签发的代理证书）…\n'
    "$src/proxypilot" --config "$profile" install --phase panel
}
field() { jq -er "$1" "$profile"; }
certificate_setup() (
    # Keep credentials out of the parent shell, arguments and tracing.
    set +x
    if [[ $(field '.acme.challenge // "dns-01"') == http-01 ]]; then
        printf '正在通过 HTTP-01 自动签发代理证书…\n'
        stage cert
        return
    fi
    if [[ -f $root/cert-stage/fullchain.pem ]]; then
        printf '已找到暂存证书，先验证并继续部署，无需再次粘贴令牌。\n'
        stage cert
        return
    fi
    local zone
    zone=$(field '.domains.zone')
    cat <<EOF

此部署之前已选用 DNS-01。首次签发需要 Cloudflare 授权。已有令牌可直接粘贴。
1. 登录 Cloudflare 并打开链接
https://dash.cloudflare.com/profile/api-tokens?permissionGroupKeys=%5B%7B%22key%22%3A%22dns%22%2C%22type%22%3A%22edit%22%7D%2C%7B%22key%22%3A%22zone%22%2C%22type%22%3A%22read%22%7D%5D&accountId=%2A&zoneId=all&name=ProxyPilot
2. 在「区域资源」选「包括 → 特定区域 → $zone」，确认权限为「DNS 编辑」和「区域读取」。
3. 点「继续以显示摘要 → 创建令牌」，把令牌粘贴到这里。
输入不会显示。留空回车可暂停。授权详情见 README。
EOF
    CF_Token=$(systemd-ask-password --timeout=0 --echo=no '在此粘贴 Cloudflare 令牌：') ||
        stop '输入已中断，重新运行安装命令可继续'
    [[ -n $CF_Token ]] || stop '未输入令牌，已保留进度'
    export CF_Token
    if ! stage cert; then
        stop '证书阶段未完成。请按上方报错检查域名、授权范围和网络，再重跑安装命令。请勿发送令牌。'
    fi
)
save_caddy_auth() (
    set +x
    local user=$1 auth=$2 password caddy_hash pending=''
    trap 'if [[ -n $pending ]]; then unlink "$pending"; fi' EXIT
    password=$(systemd-ask-password --timeout=0 --echo=no '粘贴独立的 Caddy 密码后按回车（输入不显示）：') ||
        stop '密码输入已中断，可重跑安装命令继续'
    [[ -n $password ]] || stop '密码不能为空，可重跑安装命令继续'
    if (( $(printf '%s' "$password" | wc -c) > 72 )); then
        stop 'Caddy 密码最多 72 字节，可重跑后输入较短密码'
    fi
    printf '正在生成 Caddy 密码哈希…\n'
    caddy_hash=$(printf '%s\n' "$password" |
        timeout 30 docker compose --project-name proxypilot --project-directory "$root" \
            -f "$root/compose.yaml" exec -T caddy caddy hash-password --algorithm bcrypt 2>/dev/null) ||
        stop '生成 Caddy 密码哈希失败或超时，请检查 Caddy 容器后重跑安装命令'
    unset password
    pending=$(mktemp "$base/.auth-XXXXXX")
    printf '%s' "$caddy_hash" |
        jq -Rse --arg user "$user" 'select(test("^\\$2[aby]\\$[0-9]{2}\\$[./A-Za-z0-9]{53}$")) | {username:$user,hash:.}' >"$pending" ||
        stop 'Caddy 返回的哈希格式不符合配置要求，未保存凭据'
    ln "$pending" "$auth"
)
panel_setup() {
    local loop auth user
    loop=$(field '.ports.panel_loopback')
    cat <<EOF
请在自己的电脑另开 SSH 终端，将 USER 换成登录用户名：
ssh -N -p $(field '.host.ssh_port') -L $loop:127.0.0.1:$loop USER@$(field '.host.public_ipv4')
浏览器打开 http://127.0.0.1:$loop/app/
登录 S-UI 管理员账户（首次尝试 admin，以所选版本初始化说明为准）。
更换默认用户名和密码，重新登录。Trusted Proxies 只填 $(field '.network.caddy_ip')。
设置容器内 TCP 8443 的 TLS 入站，客户端统一使用公网 TCP 8443。
证书 /app/cert/current/fullchain.pem，私钥 /app/cert/current/key.pem。
EOF
    confirm '已更换 S-UI 管理员凭据、验证登录并设置可信代理？'
    auth=$base/caddy-auth.json
    if [[ ! -e $auth ]]; then
        user=$(ask '独立的 Caddy 管理入口用户名：')
        [[ $user =~ ^[A-Za-z0-9_-]{1,64}$ ]] || stop '用户名格式无效'
        save_caddy_auth "$user" "$auth"
    fi
    printf '正在验证并发布 Caddy 管理入口…\n'
    stage publish --auth-file "$auth" --panel-initialized --trusted-proxy-confirmed
}
single_port_plan() {
    jq -e '.ports.proxy_tcp == 8443 and .ports.proxy_range == null' "$profile" >/dev/null
}
retry_plan() (
    local choice archive
    if [[ -d $root ]]; then
        [[ -f $base/.proxypilot-bootstrap && ! -L $root ]] || stop '已有部署目录，未确认归属，保持只读'
        if [[ -e $root/.proxypilot.lock || -L $root/.proxypilot.lock ]]; then
            [[ -f $root/.proxypilot.lock && ! -L $root/.proxypilot.lock ]] || stop '部署锁路径异常'
            exec 7<"$root/.proxypilot.lock"
            flock -n 7 || stop '已有部署任务运行中'
        fi
        local existing
        existing=$(find "$root" -mindepth 1 -maxdepth 1 ! -name .proxypilot.lock -print -quit)
        [[ -z $existing ]] || stop '部署目录已有文件，不能重新规划；请检查现场'
    fi
    [[ -f $profile ]] || return 0
    [[ -f $base/.proxypilot-bootstrap && ! -L $base/.proxypilot-bootstrap &&
       $(cat "$base/.proxypilot-bootstrap") == proxypilot-bootstrap-v1 &&
       ! -e $base/.bootstrap.lock && ! -L $base/.bootstrap.lock &&
       ! -L $base/cli ]] || stop '引导目录未纳管或仍被锁定，保留现场'
    printf '发现上次未完成的规划。重新填写会归档旧规划和工具入口，保留 Docker 及已下载的工具。\n'
    if single_port_plan; then
        choice=$(ask '1 保留规划并刷新工具入口，2 从头填写，回车退出：')
    else
        choice=$(ask '旧规划与 8443/TCP 单端口不兼容。输入 2 从头填写，回车退出：')
        [[ $choice == 2 ]] || stop '保留原规划'
    fi
    [[ $choice == 1 || $choice == 2 ]] || stop '保留原规划'
    archive=$(mktemp -d "$base/previous-XXXXXX")
    printf '旧现场保存在 %s\n' "$archive"
    if [[ -d $base/cli ]]; then mv -- "$base/cli" "$archive/cli"; fi
    if [[ $choice == 2 ]]; then mv -- "$profile" "$archive/plan.json"; fi
)
wizard() {
    local base=/opt/proxypilot-setup root=/opt/s-ui cli profile phase
    cli=$base/cli/proxypilot
    profile=$base/plan.json
    exec 8>/run/proxypilot-setup.lock
    flock -n 8 || stop '已有安装任务'
    if [[ -e $base || -L $base ]]; then
        [[ -d $base && ! -L $base && $(stat -c '%u:%a' "$base") == 0:700 ]] || stop '安装工具目录归属或权限不符'
    fi
    if [[ -e $profile || -L $profile ]]; then
        [[ -f $profile && ! -L $profile ]] || stop '规划路径异常，保留现场'
    fi
    if [[ -e $root || -L $root ]]; then
        [[ -d $root && ! -L $root && ! -L $base ]] || stop '已有部署目录，未确认归属，保持只读'
        if [[ -f $root/state/install.json ]]; then
            if [[ ! -f $profile ]] || ! single_port_plan; then stop '已有部署缺少兼容的单端口规划，请先检查旧部署；未修改'; fi
            [[ $(stat -c '%u:%a' "$root") == 0:700 && ! -L $root/runtime && ! -L $root/runtime/proxypilot ]] || stop '运行目录权限或路径不符'
            jq -e '.owner=="proxypilot" and .project=="proxypilot"' "$root/state/install.json" >/dev/null || stop '部署归属不符'
            jq -es 'length==2 and .[0]==.[1]' "$profile" "$root/deployment.json" >/dev/null || stop '已有部署配置不同，请人工检查'
        fi
    fi
    if [[ ! -f $root/state/install.json ]]; then
        retry_plan
        PROXYPILOT_WIZARD=1 bash "$src/bootstrap.sh" --prefix "$base"
        if [[ -f $profile ]]; then
            jq '{host,domains,ports,images}' "$profile"
            confirm '继续使用已保存的安装规划？'
        else
            plan
        fi
        stage prepare
    fi
    cli=$root/runtime/proxypilot
    profile=$root/deployment.json
    phase=$(jq -er '.phase' "$root/state/install.json")
    case "$phase" in
        prepared) stage web ;&
        web) certificate_setup ;&
        cert) panel_stage ;&
        panel) panel_setup ;&
        publish) printf '管理入口 https://%s/app/，先用 Caddy 用户，再用已修改的 S-UI 管理员账户。请完成独立客户端验收，见 README。\n' "$(field '.domains.panel')" ;;
        *) stop '未知部署阶段' ;;
    esac
}
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    [[ $EUID == 0 && -t 0 ]] || stop '请在交互式终端运行 sudo bash install.sh'
    src=$(cd -- "$(dirname -- "$0")" && pwd -P)
    wizard
fi
