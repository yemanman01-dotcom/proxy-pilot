#!/usr/bin/env bash
render_compose() {
    jq '{services:{"s-ui":{image:.images.sui,hostname:"s-ui",tty:true,entrypoint:"./entrypoint.sh",
        restart:"unless-stopped",logging:{driver:"json-file",options:{"max-size":"10m","max-file":"3"}},
        volumes:["./db:/app/db","./cert:/app/cert:ro"],expose:["2095","2096"],
        ports:["127.0.0.1:\(.ports.panel_loopback):2095/tcp","0.0.0.0:8443:8443/tcp"],
        networks:{backend:{ipv4_address:.network.sui_ip}}},
        caddy:{image:.images.caddy,restart:"unless-stopped",
        logging:{driver:"json-file",options:{"max-size":"10m","max-file":"3"}},
        ports:["0.0.0.0:80:80/tcp","0.0.0.0:443:443/tcp"],
        volumes:(["./caddy/conf:/etc/caddy:ro","./caddy/data:/data","./caddy/config:/config"]
            + (if .acme.challenge == "http-01" then ["./caddy/acme-webroot:/srv/acme:ro"] else [] end)),
        networks:{backend:{ipv4_address:.network.caddy_ip}}}},
        networks:{backend:{driver:"bridge",ipam:{config:[{subnet:.network.subnet,
        gateway:.network.gateway,ip_range:.network.dynamic_range}]}}}}' <<<"$CONFIG"
}
caddy_config() {
    local panel subscription
    panel=$(cfg '.domains.panel'); subscription=$(cfg '.domains.subscription')
    if [[ $(cfg '.acme.challenge // "dns-01"') == http-01 ]]; then
        cat <<EOF
http://$(cfg '.domains.proxy') {
    @challenge path_regexp ^/[.]well-known/acme-challenge/[A-Za-z0-9_-]+$
    handle @challenge {
        root * /srv/acme
        file_server
    }
    handle {
        respond 404
    }
}
EOF
    fi
    if [[ $# == 0 ]]; then
        printf '%s {\n    respond "Setup incomplete" 503\n}\n' "$panel" "$subscription"
        return
    fi
    local auth=$1 user hash
    private_file "$auth"
    jq -e '.username | type == "string" and test("^[A-Za-z0-9_-]{1,64}$")' "$auth" >/dev/null 2>&1 || die 'Caddy 用户名无效'
    jq -e '.hash | type == "string" and test("^\\$2[aby]\\$[0-9]{2}\\$[./A-Za-z0-9]{53}$")' "$auth" >/dev/null 2>&1 || die 'Caddy 凭据需要 bcrypt hash'
    user=$(jq -r '.username' "$auth"); hash=$(jq -r '.hash' "$auth")
    cat <<EOF
$panel {
    basic_auth {
        $user $hash
    }
    header {
        X-Content-Type-Options nosniff
        Referrer-Policy no-referrer
        Strict-Transport-Security "max-age=86400"
        -Server
    }
    reverse_proxy s-ui:2095 {
        header_up -Authorization
    }
}
$subscription {
    header {
        X-Content-Type-Options nosniff
        Referrer-Policy no-referrer
        Strict-Transport-Security "max-age=86400"
        -Server
    }
    header Cache-Control "no-store"
    reverse_proxy s-ui:2096
}
EOF
}
preflight() {
    [[ -f /etc/os-release && $EUID == 0 ]] || die '需要在 Ubuntu 24.04 目标机以 root 执行'
    # Parse data; never source host or deployment configuration as shell code.
    if ! grep -Eq '^ID="?ubuntu"?$' /etc/os-release || ! grep -Eq '^VERSION_ID="?24\.04"?$' /etc/os-release; then die '仅支持 Ubuntu 24.04'; fi
    local tool version
    for tool in docker curl openssl systemctl ip ss dig flock timeout jq sha256sum find realpath; do need "$tool"; done
    version=$(run docker version --format '{{.Server.Version}}')
    [[ ${version%%.*} =~ ^[0-9]+$ && ${version%%.*} -ge 28 ]] || die '需要 Docker Engine 28+'
    version=$(run docker compose version --short); version=${version#v}
    [[ ${version%%.*} =~ ^[0-9]+$ && ${version%%.*} -ge 2 ]] || die '需要 Compose v2+'
}
network_check() {
    local existing=${1:-0} ids data found=0 spec actual expected endpoints name address labels
    ids=$(run docker network ls -q)
    local -a networks=()
    while IFS= read -r id; do [[ -z $id ]] || networks+=("$id"); done <<<"$ids"
    data='[]'
    if [[ -n $ids ]]; then data=$(run docker network inspect "${networks[@]}"); fi
    jq -e 'type == "array"' <<<"$data" >/dev/null || die '网络元数据无效'
    expected=$(cfg '.network')
    # Reuse the exact IPv4/CIDR arithmetic used by configuration validation.
    local jq_defs
    jq_defs=$(sed '/^def valid_config:/,$d' "$PILOT_HOME/lib/config.jq")
    while IFS= read -r spec; do
        [[ -n $spec ]] || continue
        actual=$(jq -r '.config.Subnet' <<<"$spec")
        [[ $actual != *:* ]] || continue
        if jq -en --arg s "$actual" --arg t "$(cfg '.network.subnet')" \
            "$jq_defs (\$s|cidr) as \$s | (\$t|cidr) as \$t | \$s.lo <= \$t.hi and \$t.lo <= \$s.hi" >/dev/null 2>&1; then
            [[ $existing == 1 ]] || die '目标子网已占用；不自动迁移'
            jq -e --arg p "$PROJECT" --argjson n "$expected" \
                '.labels["com.docker.compose.project"] == $p and .labels["com.docker.compose.network"] == "backend"
                and .config.Subnet == $n.subnet and .config.Gateway == $n.gateway and .config.IPRange == $n.dynamic_range' <<<"$spec" >/dev/null || die '已有网络归属或 IPAM 不符'
            endpoints=$(jq -c '.endpoints // {} | .[]' <<<"$spec")
            while IFS= read -r endpoint; do
                [[ -n $endpoint ]] || continue
                address=$(jq -r '.IPv4Address | split("/")[0]' <<<"$endpoint")
                local service=
                [[ $address != "$(cfg '.network.caddy_ip')" ]] || service=caddy
                [[ $address != "$(cfg '.network.sui_ip')" ]] || service=s-ui
                if [[ -n $service ]]; then
                    name=$(jq -r '.Name' <<<"$endpoint")
                    labels=$(run docker inspect "$name")
                    jq -e --arg p "$PROJECT" --arg s "$service" \
                        '.[0].Config.Labels | .["com.docker.compose.project"] == $p and .["com.docker.compose.service"] == $s' <<<"$labels" >/dev/null || die '静态 IP 被意外端点占用'
                fi
            done <<<"$endpoints"
            found=1
        else
            # Distinguish a non-overlap (exit 1) from malformed network metadata.
            jq -en --arg s "$actual" "$jq_defs \$s|cidr" >/dev/null 2>&1 || die '网络子网元数据无效'
        fi
    done < <(jq -c '.[] | . as $n | (.IPAM.Config // [])[] | select(.Subnet != null) |
        {config:.,labels:($n.Labels // {}),endpoints:$n.Containers}' <<<"$data")
    NETWORK_FOUND=$found
}
network_existing() { network_check 1; [[ $NETWORK_FOUND == 1 ]] || die '项目网络缺失'; }
dns_check() {
    local local_addresses key answers v4 v6 domain
    local_addresses=$(run ip -j address show | jq '[.[].addr_info[]? | select(.scope == "global") | .local]')
    for key in panel subscription proxy; do
        domain=$(cfg ".domains.$key")
        # Query both families explicitly; getent ahosts may suppress AAAA when
        # the host has no IPv6 interface, hiding a stale public DNS record.
        v4=$(run dig +time=5 +tries=1 +noall +answer "$domain" A | awk '$4 == "A" {print $5}')
        v6=$(run dig +time=5 +tries=1 +noall +answer "$domain" AAAA | awk '$4 == "AAAA" {print $5}')
        if [[ $(cfg '.host.public_ipv4 // "unset"') != unset ]]; then
            [[ -n $v4 ]] || die "domains.$key 未查到 A 记录，请检查 DNS 解析和生效时间"
            [[ $v4 != *$'\n'* ]] || die "domains.$key 有多条 A 记录，请只保留规划的公网 IPv4"
            [[ $v4 == "$(cfg '.host.public_ipv4')" ]] || die "domains.$key 的 A 记录与规划的公网 IPv4 不一致，请核对输入并设置 DNS only"
        fi
        answers=$(printf '%s\n%s\n' "$v4" "$v6" | sed '/^$/d' | sort -u)
        [[ -n $answers ]] || die 'DNS 解析失败'
        jq -en --arg a "$answers" --argjson local "$local_addresses" \
            '$a|split("\n")|all(.[]; . as $ip | $local|index($ip) != null)' >/dev/null || die 'DNS 未全部直指目标机；检查 A/AAAA 和 DNS only'
    done
}
port_check() {
    local ports
    ports=$(run ss -H -ltn | awk '{n=split($4,a,":"); print a[n]}')
    if grep -Eq "^(80|443|$(cfg '.ports.panel_loopback')|2096|$(cfg '.ports.proxy_tcp'))$" <<<"$ports"; then die '目标端口被占用；不自动接管'; fi
}
install_runtime() {
    local file name
    mkdir -p "$ROOT/runtime/lib"
    for file in "$PILOT_HOME"/lib/*.sh "$PILOT_HOME"/lib/*.jq; do
        name=$(basename "$file")
        atomic "$ROOT/runtime/lib/$name" <"$file"
    done
    atomic "$ROOT/runtime/proxypilot" 700 <"$PILOT_HOME/proxypilot"
}
prepare() {
    preflight
    if [[ -f $ROOT/state/install.json ]]; then managed; network_check 1; compose config -q; return; fi
    [[ -z $(find "$ROOT" -mindepth 1 -maxdepth 1 ! -name .proxypilot.lock -print -quit) ]] || die '目录非空且未纳管；保留既有数据'
    [[ -z $(run docker ps -aq --filter "label=com.docker.compose.project=$PROJECT") ]] || die '同名 Compose 项目已存在'
    network_check
    port_check
    dns_check
    local ref directory
    for ref in "$(cfg '.images.sui')" "$(cfg '.images.caddy')"; do RUN_TIMEOUT=900 run docker pull "$ref" >/dev/null; done
    for directory in db cert cert-stage caddy/conf caddy/data caddy/config state backups acme; do mkdir -p "$ROOT/$directory"; done
    if [[ $(cfg '.acme.challenge // "dns-01"') == http-01 ]]; then
        mkdir -p "$ROOT/caddy/acme-webroot/.well-known/acme-challenge"
        chmod 755 "$ROOT/caddy/acme-webroot" "$ROOT/caddy/acme-webroot/.well-known" \
            "$ROOT/caddy/acme-webroot/.well-known/acme-challenge"
    fi
    printf '%s\n' "$CONFIG" | atomic "$ROOT/deployment.json"
    render_compose | atomic "$ROOT/compose.yaml"
    caddy_config | atomic "$ROOT/caddy/conf/Caddyfile"
    install_runtime
    mark prepared
    compose config -q
}
http_probe() {
    local url=$1 domain=$2 secret=$3 bypass=$4 max_time=${5:-30}
    local -a args=(curl -q --silent --max-time "$max_time" --connect-timeout 10 --proto '=https,http'
        --output /dev/null --write-out '%{http_code} %{redirect_url}' --noproxy "$bypass")
    [[ -z $domain ]] || args+=(--resolve "$domain:443:127.0.0.1")
    # Secrets go through stdin, never argv or exported variables.
    printf '%s\nurl = %s\n' "$secret" "$(jq -Rn --arg v "$url" '$v')" |
        timeout "$((max_time + 5))" "${args[@]}" --config - 2>/dev/null
}
curl_check() {
    local url=$1 expected=${2:-200} domain=${3:-} secret=${4:-} proxy=${5:-0} reply bypass='*'
    if [[ $proxy == 1 ]]; then bypass=''; fi
    reply=$(http_probe "$url" "$domain" "$secret" "$bypass") || die 'HTTP/TLS 连接失败'
    [[ ${reply%% *} == "$expected" ]] || die 'HTTP/TLS 探测状态不符'
}
panel_http_check() {
    local url=$1 domain=${2:-} secret=${3:-} reply
    PANEL_HTTP_STATUS='连接失败'
    reply=$(http_probe "$url" "$domain" "$secret" '*' 10) || return 1
    if [[ ${reply%% *} == 200 ]]; then return 0; fi
    PANEL_HTTP_STATUS="HTTP ${reply%% *}"
    case "${reply%% *}" in
        301|302|303|307|308)
            # curl reports the normalized target. Request only the expected login URL.
            [[ ${reply#* } == "${url}login" ]] || return 1
            PANEL_HTTP_STATUS='登录页连接失败'
            reply=$(http_probe "${url}login" "$domain" "$secret" '*' 10) || return 1
            PANEL_HTTP_STATUS="登录页 HTTP ${reply%% *}"
            [[ ${reply%% *} == 200 ]];;
        *) return 1;;
    esac
}
web_check() {
    local setup=${1:-0} code=401 panel
    panel=$(cfg '.domains.panel')
    [[ $setup == 0 ]] || code=503
    curl_check "https://$panel$(cfg '.panel_path')" "$code" "$panel"
    if [[ $setup == 1 ]]; then
        local sub; sub=$(cfg '.domains.subscription')
        curl_check "https://$sub$(cfg '.subscription_path')" 503 "$sub"
    fi
}
wait_web() {
    local attempt
    for attempt in {1..12}; do
        if check_action web_check "$1"; then return; fi
        [[ $attempt == 12 ]] || sleep 5
    done
    die '等待 Web TLS 超时；保留现场，可重试原阶段'
}
install() {
    local phase=$1 auth=$2 initialized=$3 trusted=$4 browser_setup=${5:-0} current
    if [[ $phase == prepare ]]; then prepare; return; fi
    managed
    RUN_CONTEXT="安装阶段 $phase Docker 前置检查" preflight
    RUN_CONTEXT="安装阶段 $phase Docker 网络检查" network_check 1
    current=$(state | jq -r '.phase')
    case "$phase" in
        web)
            [[ $current == prepared || $current == web ]] || die '不覆盖已上线服务的 Web 配置'
            compose up -d --no-deps caddy >/dev/null
            wait_web 1;;
        cert)
            [[ $current == web || $current == cert ]] || die '代理签发前必须完成 Web TLS'
            web_check 1
            cert_issue;;
        panel)
            [[ $current == cert || $current == panel ]] || die '启动面板前必须完成代理证书'
            RUN_CONTEXT='验证现有代理证书' validate_pair "$ROOT/cert/current"
            RUN_CONTEXT='启动 S-UI 容器' compose up -d --no-deps s-ui >/dev/null
            RUN_CONTEXT='查询 S-UI 和 Caddy 容器状态' require_running
            local attempt panel_url
            panel_url="http://127.0.0.1:$(cfg '.ports.panel_loopback')$(cfg '.panel_path')"
            for attempt in {1..12}; do
                if panel_http_check "$panel_url"; then break; fi
                [[ $attempt != 12 ]] || die "面板 HTTP 未就绪（$PANEL_HTTP_STATUS）"
                sleep 3
            done;;
        publish)
            [[ $current == panel || $current == publish ]] || die '发布前必须完成面板阶段'
            [[ -n $auth ]] || die '发布前必须通过 --auth-file 设置独立的 Caddy 凭据'
            [[ $browser_setup == 1 || ( $initialized == 1 && $trusted == 1 ) ]] ||
                die '需要 --browser-setup 或既有流程的人工初始化确认'
            caddy_config "$auth" | atomic "$ROOT/caddy/conf/Caddyfile.candidate"
            compose exec -T caddy caddy validate --config /etc/caddy/Caddyfile.candidate --adapter caddyfile >/dev/null
            if ! cmp -s "$ROOT/caddy/conf/Caddyfile" "$ROOT/caddy/conf/Caddyfile.candidate"; then
                atomic "$ROOT/caddy/conf/Caddyfile.previous" <"$ROOT/caddy/conf/Caddyfile"
            fi
            invalidate
            atomic "$ROOT/caddy/conf/Caddyfile" <"$ROOT/caddy/conf/Caddyfile.candidate"
            compose exec -T caddy caddy reload --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null
            web_check
            if [[ $browser_setup == 1 ]]; then
                jq -n '{source:"browser-setup-pending",at:(now|floor),default_credentials_changed:false,trusted_proxy_exact:false}'
            else
                jq -n '{source:"operator-confirmation",at:(now|floor),default_credentials_changed:true,trusted_proxy_exact:true}'
            fi | atomic "$ROOT/state/panel-confirmation.json";;
    esac
    mark "$phase"
}
