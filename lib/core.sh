#!/usr/bin/env bash
# shellcheck disable=SC2034
exec 3>&2
die() { FAIL_REPORTED=1; printf 'FAIL %s\n' "$*" >&3; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "缺少前置工具：$1"; }
run() {
    local rc diagnostic
    if [[ ${RUN_CONTEXT:-} == '启动 S-UI 容器' ]]; then
        # Compose errors can include addresses or paths. Only print fixed categories.
        if diagnostic=$(LC_ALL=C timeout "${RUN_TIMEOUT:-180}" "$@" 2>&1 >/dev/null); then return; else rc=$?; fi
        case "$diagnostic" in
            *'port is already allocated'*|*'address already in use'*) die '启动 S-UI 容器失败：代理 8443 或面板回环端口已被占用，检查监听进程和其他容器的端口映射';;
            *'no space left on device'*) die '启动 S-UI 容器失败：Docker 存储空间或 inode 不足';;
            *'exec format error'*|*'entrypoint.sh'*'no such file or directory'*) die '启动 S-UI 容器失败：检查镜像的架构与入口脚本';;
            *'iptables'*|*'nftables'*) die '启动 S-UI 容器失败：Docker 无法配置防火墙或转发规则，请在 VPS 本地检查 Docker 服务';;
        esac
    else
        if timeout "${RUN_TIMEOUT:-180}" "$@" 2>/dev/null; then return; else rc=$?; fi
    fi
    if [[ $rc == 124 ]]; then die "${RUN_CONTEXT:-外部命令}超时；操作停止"; fi
    die "${RUN_CONTEXT:-外部命令}失败（退出码 $rc）；操作停止，原始输出已隐藏"
}
cfg() { jq -er "$1" <<<"$CONFIG"; }
new_work() { if [[ -z ${WORK:-} ]]; then WORK=$(mktemp -d); fi; }
atomic() {
    local dest=$1 mode=${2:-600} pending
    mkdir -p -- "$(dirname -- "$dest")"
    pending=$(mktemp "$(dirname -- "$dest")/.pending-XXXXXX")
    cat >"$pending"
    chmod "$mode" "$pending"
    mv -f -- "$pending" "$dest"
}
json_file() { jq -e . "$1" 2>/dev/null || die '无法读取 JSON 文件；检查路径、权限和格式'; }
load_config() {
    need jq
    need realpath
    CONFIG=$(jq -e -L "$PILOT_HOME/lib" -f "$PILOT_HOME/lib/config.jq" "$1" 2>/dev/null) || die '配置校验失败；请对照 deployment.example.yaml'
    ROOT=$(cfg '.host.install_dir')
    [[ $ROOT != */ && $ROOT != *//* && $ROOT != */./* && $ROOT != */../* && $ROOT != */. && $ROOT != */.. ]] || die 'install_dir 必须是规范绝对路径'
    local ancestor=$ROOT
    while [[ ! -e $ancestor && ! -L $ancestor ]]; do
        ancestor=${ancestor%/*}
        [[ -n $ancestor ]] || ancestor=/
    done
    [[ $(realpath "$ancestor" 2>/dev/null) == "$ancestor" ]] || die 'install_dir 不能包含符号链接'
    CONFIG_PATH=$1
    PROJECT=$(cfg '.project')
}
compose() { run docker compose --project-name "$PROJECT" --project-directory "$ROOT" -f "$ROOT/compose.yaml" "$@"; }
lock() {
    need flock
    mkdir -p -- "$ROOT"
    [[ ! -L $ROOT && ! -L $ROOT/.proxypilot.lock ]] || die '安装目录或锁不能是符号链接'
    if [[ ${PROXYPILOT_LOCK_HELD:-} == 9 ]]; then
        [[ $ROOT/.proxypilot.lock -ef /dev/fd/9 ]] || die '无效的继承锁'
    else
        exec 9>>"$ROOT/.proxypilot.lock"
    fi
    flock -n 9 || die '已有运维或证书发布操作正在执行'
    export PROXYPILOT_LOCK_HELD=9
}
state() { if [[ -f $ROOT/state/install.json ]]; then json_file "$ROOT/state/install.json"; else printf '{}\n'; fi; }
mark() {
    state | jq --arg phase "$1" --arg project "$PROJECT" --arg auth "${2:-}" \
        '. + {owner:"proxypilot",project:$project,phase:$phase,updated:(now|floor)} | if $auth == "" then . else .panel_auth=$auth end' | atomic "$ROOT/state/install.json"
}
managed() {
    state | jq -e --arg p "$PROJECT" '.owner == "proxypilot" and .project == $p' >/dev/null || die '未纳管部署；保留现场，先执行 doctor'
    [[ $(json_file "$ROOT/deployment.json" | jq -Sc .) == "$(jq -Sc . <<<"$CONFIG")" ]] || die '配置与已安装配置不同；使用目标机 deployment.json'
    cmp -s "$ROOT/compose.yaml" <(render_compose) || die 'Compose 与纳管配置不同；保留手工修改，停止操作'
}
invalidate() { if [[ -e $ROOT/cert/.live ]]; then unlink "$ROOT/cert/.live"; fi; }
running() {
    local ids
    ids=$(compose ps --status running -q)
    if [[ -n $ids ]]; then
        # Container IDs are Docker-generated hexadecimal strings, never user input.
        local -a values=()
        while IFS= read -r id; do [[ -z $id ]] || values+=("$id"); done <<<"$ids"
        run docker inspect "${values[@]}" | jq -r '.[].Config.Labels["com.docker.compose.service"]' | sort
    fi
}
require_running() {
    local services
    services=$(running)
    [[ $services == $'caddy\ns-ui' ]] || die '所需容器未运行；请执行 doctor'
}
private_file() {
    [[ -f $1 && ! -L $1 ]] || die '凭据必须是普通文件'
    local mode
    mode=$(stat -c '%a' "$1" 2>/dev/null) || mode=$(stat -f '%Lp' "$1")
    [[ $mode == 600 || $mode == 400 ]] || die '凭据文件权限必须为 600/400'
}
image_ref() {
    jq -en --arg v "$1" '$v | type == "string" and test("^[A-Za-z0-9][A-Za-z0-9._/:@-]*@sha256:[0-9a-f]{64}$") and (contains(":latest@")|not)' >/dev/null || die '镜像必须显式指定 repository@sha256:<64位摘要>'
}
# Execute checks in a fresh Bash process. This preserves errexit even when the
# caller tests the exit status (Bash otherwise disables it inside functions).
check_action() { bash "$PILOT_HOME/lib/check.sh" "$CONFIG_PATH" "$@" >/dev/null 2>&1; }
on_exit() {
    local rc=$?
    trap - EXIT ERR INT TERM
    set +e
    if [[ ${QUIESCED:-0} == 1 && ( $rc == 0 || ${RESUME_ON_ERROR:-0} == 1 ) ]]; then
        resume_services || rc=1
    fi
    [[ -z ${WORK:-} ]] || rm -rf -- "$WORK"
    if [[ $rc != 0 && ${FAIL_REPORTED:-0} == 0 ]]; then
        printf 'FAIL 操作停止；保留部署现场，原始错误输出已隐藏\n' >&3
    fi
    exit "$rc"
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
# shellcheck source=lib/install.sh
source "$PILOT_HOME/lib/install.sh"
# shellcheck source=lib/certificates.sh
source "$PILOT_HOME/lib/certificates.sh"
# shellcheck source=lib/verification.sh
source "$PILOT_HOME/lib/verification.sh"
# shellcheck source=lib/maintenance.sh
source "$PILOT_HOME/lib/maintenance.sh"
usage() {
    cat <<'EOF'
ProxyPilot — Bash 分阶段部署及运维（目标 Ubuntu 主机执行）
用法：proxypilot --config FILE COMMAND [OPTIONS]
命令：validate | doctor | status | backup | cert-deploy
      install --phase prepare|web|cert|panel|publish
              [--auth-file FILE --browser-setup]
              [--panel-initialized --trusted-proxy-confirmed]
      accept --credentials-file FILE
      upgrade --component sui|caddy --image REPOSITORY@sha256:DIGEST
      rollback --backup DIRECTORY
EOF
}
main() {
    local input='' command='' phase='' auth='' initialized=0 trusted=0 browser_setup=0 credentials='' component='' image='' saved=''
    if [[ $# == 0 || ${1:-} == --help || ${1:-} == -h ]]; then usage; return; fi
    [[ $# -ge 3 && $1 == --config ]] || die '先指定 --config FILE；使用 --help 查看用法'
    input=$2; command=$3; shift 3
    case "$command" in validate|doctor|status|backup|cert-deploy|install|accept|upgrade|rollback) ;; *) die '未知命令' ;; esac
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --phase|--auth-file|--credentials-file|--component|--image|--backup)
                [[ $# -ge 2 && -n $2 ]] || die '选项缺少值'
                case "$command:$1" in
                    install:--phase) phase=$2;; install:--auth-file) auth=$2;;
                    accept:--credentials-file) credentials=$2;; upgrade:--component) component=$2;;
                    upgrade:--image) image=$2;; rollback:--backup) saved=$2;; *) die '该命令不支持此选项';;
                esac; shift 2;;
            --browser-setup) [[ $command == install ]] || die '选项不适用'; browser_setup=1; shift;;
            --panel-initialized) [[ $command == install ]] || die '选项不适用'; initialized=1; shift;;
            --trusted-proxy-confirmed) [[ $command == install ]] || die '选项不适用'; trusted=1; shift;;
            *) die '未知选项；使用 --help 查看用法';;
        esac
    done
    load_config "$input"
    if [[ $command == validate ]]; then printf 'PASS 配置校验\n'; return; fi
    need timeout
    if [[ $command == doctor || $command == status ]]; then FAIL_REPORTED=1; doctor; return; fi
    case "$command" in
        install)
            case "$phase" in prepare|web|cert|panel|publish) ;; *) die '必须指定有效 --phase';; esac
            [[ $browser_setup == 0 || ( $phase == publish && $initialized == 0 && $trusted == 0 ) ]] ||
                die '浏览器初始化选项仅用于 publish，不能与人工确认并用';;
        accept) [[ -n $credentials ]] || die '需要 --credentials-file';;
        upgrade)
            case "$component" in sui|caddy) ;; *) die '需要有效 --component';; esac
            [[ -n $image ]] || die '需要 --image';;
        rollback) [[ -n $saved ]] || die '需要 --backup';;
    esac
    lock
    case "$command" in
        install) install "$phase" "$auth" "$initialized" "$trusted" "$browser_setup"; printf 'PASS 安装阶段：%s\n' "$phase";;
        cert-deploy) cert_deploy; printf 'PASS 证书校验与发布\n';;
        accept) accept "$credentials"; printf 'PASS HTTP/TLS/所提供客户端代理探测；入站映射及 S-UI 登录需人工核验\n';;
        backup) backup; printf 'PASS 备份：%s\n' "$BACKUP_ID";;
        upgrade) upgrade "$component" "$image"; printf 'PASS 升级；备份：%s；必须重新 accept\n' "$BACKUP_ID";;
        rollback) rollback "$saved"; printf 'PASS 回滚；备份：%s；必须重新 accept\n' "$BACKUP_ID";;
    esac
}
