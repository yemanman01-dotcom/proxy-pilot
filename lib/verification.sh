#!/usr/bin/env bash
compose_check() { compose config -q; }
cert_check() { validate_pair "$ROOT/cert/current"; }
timer_check() { run systemctl is-active "$PROJECT-acme-renew.timer" >/dev/null; }
proxy_tls() {
    validate_pair "$ROOT/cert/current"
    local domain expected actual tls
    domain=$(cfg '.domains.proxy')
    new_work
    tls=$(mktemp "$WORK/tls-XXXXXX")
    RUN_TIMEOUT=20 run openssl s_client -connect "$domain:$(cfg '.ports.proxy_tcp')" -servername "$domain" \
        -verify_return_error -verify_hostname "$domain" </dev/null >"$tls"
    expected=$(run openssl x509 -in "$ROOT/cert/current/fullchain.pem" -outform DER | sha256sum)
    actual=$(run openssl x509 -in "$tls" -outform DER | sha256sum)
    [[ $actual == "$expected" ]] || die '代理端口实际证书与发布证书不同'
}
verify_images() {
    local ids data entry service component ref actual
    ids=$(compose ps -q)
    local -a values=()
    while IFS= read -r id; do [[ -z $id ]] || values+=("$id"); done <<<"$ids"
    [[ -n $ids && ${#values[@]} == 2 ]] || die '需要两个项目容器'
    data=$(run docker inspect "${values[@]}")
    [[ $(jq -c '[.[].Config.Labels["com.docker.compose.service"]]|sort' <<<"$data") == '["caddy","s-ui"]' ]] || die '容器服务与项目不符'
    while IFS= read -r entry; do
        service=$(jq -r '.Config.Labels["com.docker.compose.service"]' <<<"$entry")
        component=caddy; [[ $service != s-ui ]] || component=sui
        ref=$(cfg ".images.$component")
        [[ $(jq -r '.Config.Image' <<<"$entry") == "$ref" ]] || die '运行镜像引用与指定 digest 不符'
        actual=$(run docker image inspect "$ref" --format '{{.Id}}')
        [[ $(jq -r '.Image' <<<"$entry") == "$actual" ]] || die '运行镜像 ID 不符'
    done < <(jq -c '.[]' <<<"$data")
}
binding() {
    local config compose_hash caddy sui_id caddy_id
    config=$(sha256sum "$ROOT/deployment.json"); config=${config%% *}
    compose_hash=$(sha256sum "$ROOT/compose.yaml"); compose_hash=${compose_hash%% *}
    caddy=$(sha256sum "$ROOT/caddy/conf/Caddyfile"); caddy=${caddy%% *}
    sui_id=$(run docker image inspect "$(cfg '.images.sui')" --format '{{.Id}}')
    caddy_id=$(run docker image inspect "$(cfg '.images.caddy')" --format '{{.Id}}')
    jq -n --arg config "$config" --arg compose "$compose_hash" --arg caddy "$caddy" --arg sui "$sui_id" --arg ci "$caddy_id" \
        '{config:$config,compose:$compose,caddy:$caddy,images:{sui:$sui,caddy:$ci}}'
}
acceptance_check() {
    local current recorded
    current=$(binding | jq -Sc .)
    recorded=$(jq -eSc '.binding' "$ROOT/cert/.live")
    [[ $current == "$recorded" ]] || die '验收记录已过期'
}
accept() {
    local credentials=$1 secret proxy auth subscription panel
    managed
    [[ $(state | jq -r '.phase') == publish ]] || die '必须先完成正式反代发布'
    invalidate
    require_running
    verify_images
    web_check
    private_file "$credentials"
    secret=$(json_file "$credentials")
    jq -e --arg host "$(cfg '.domains.subscription')" --arg path "$(cfg '.subscription_path')" '
        (.proxy | type == "string" and test("^(socks5h|http|https)://[^/[:space:]]+(:[0-9]+)?(/[^[:space:]]*)?$") and (test("[\r\n]")|not))
        and (.panel_basic | type == "string" and contains(":") and (test("[\r\n]")|not))
        and (.subscription_url | type == "string" and startswith("https://"+$host+"/") or startswith("https://"+$host+":443/"))
        and (.subscription_url | sub("^https://[^/]+";"") | startswith($path) and . != $path)
        and (.subscription_url | test("[[:space:]]")|not)' <<<"$secret" >/dev/null 2>&1 || die '验收凭据格式或订阅域名/路径无效'
    proxy=$(jq -r '.proxy' <<<"$secret"); auth=$(jq -r '.panel_basic' <<<"$secret")
    subscription=$(jq -r '.subscription_url' <<<"$secret"); panel=$(cfg '.domains.panel')
    curl_check "https://$panel$(cfg '.panel_path')" 200 "$panel" "user = $(jq -Rn --arg v "$auth" '$v')"
    curl_check "$subscription"
    proxy_tls
    curl_check "$(cfg '.probe_url')" 200 '' "proxy = $(jq -Rn --arg v "$proxy" '$v')" 1
    jq -n --argjson binding "$(binding)" '{at:(now|floor),binding:$binding,source:"executed-http-tls-proxy-probes",
        scope:"provided-independent-client; inbound mapping requires operator verification"}' | atomic "$ROOT/state/acceptance.json"
    atomic "$ROOT/cert/.live" <"$ROOT/state/acceptance.json"
}
port_bindings() {
    local data
    data=$(run docker inspect "$(compose ps -q s-ui)" "$(compose ps -q caddy)")
    jq -e --arg panel "$(cfg '.ports.panel_loopback')" --arg proxy "$(cfg '.ports.proxy_tcp')" --arg mode "$(cfg '.ports.proxy_range // "off"')" '
        def bindings($proto):
          [range(30000;31001) | tostring | {key:(. + "/" + $proto),value:[{HostIp:"0.0.0.0",HostPort:.}]}] | from_entries;
        (map(.Config.Labels["com.docker.compose.service"]) | sort) == ["caddy","s-ui"] and all(.[];
        if .Config.Labels["com.docker.compose.service"] == "s-ui" then
          .HostConfig.PortBindings == ({"2095/tcp":[{HostIp:"127.0.0.1",HostPort:$panel}],"8443/tcp":[{HostIp:"0.0.0.0",HostPort:$proxy}]}
            + (if $mode != "off" then bindings("tcp") else {} end)
            + (if $mode == "tcp+udp" then bindings("udp") else {} end))
        else .HostConfig.PortBindings == {"80/tcp":[{HostIp:"0.0.0.0",HostPort:"80"}],"443/tcp":[{HostIp:"0.0.0.0",HostPort:"443"}]} end)' <<<"$data" >/dev/null || die '端口暴露与基线不符'
}
doctor() {
    local checks='[]' failures=0 name action suggestion status phase setup=0
    phase=$(state | jq -r '.phase // ""')
    case "$phase" in prepared|web|cert|panel) setup=1;; esac
    while IFS='|' read -r name action suggestion; do
        if [[ $action == web_check ]]; then
            if check_action web_check "$setup"; then status=PASS; else status=FAIL; failures=1; fi
        elif check_action "$action"; then status=PASS; else status=FAIL; failures=1; fi
        checks=$(jq --arg n "$name" --arg s "$status" --arg t "$suggestion" \
            '. + [({check:$n,status:$s} + if $s == "FAIL" then {suggestion:$t} else {} end)]' <<<"$checks")
    done <<'EOF'
host|preflight|检查 Ubuntu 24.04、root、Docker 28+、Compose 和前置工具
ownership/config|managed|核对纳管状态及目标配置；旧部署保持只读
compose|compose_check|检查 Compose 与固定 digest
network/IPAM|network_existing|先备份，再处理目标项目 IPAM 或静态端点冲突
DNS|dns_check|核对所有 A/AAAA 直指目标机
containers|require_running|检查所需容器；Running 不能代替代理验收
image-digests|verify_images|核对容器引用和镜像 ID
proxy-certificate|cert_check|核对证书链、域名、有效期和密钥
web-TLS/auth|web_check|核对 TLS 和阶段对应的 HTTP 状态
proxy-TLS|proxy_tls|核对入站实际证书
renewal-timer|timer_check|检查续期 timer
ports|port_bindings|面板仅回环，2096 不发布，核对主代理 TCP 端口和规划的代理端口段
EOF
    if [[ -e $ROOT/cert/.live ]]; then
        if check_action acceptance_check; then status=PASS; else status=FAIL; failures=1; fi
        checks=$(jq --arg s "$status" '. + [{check:"acceptance-binding",status:$s,suggestion:"变化后重新执行 accept"}]' <<<"$checks")
    else
        checks=$(jq '. + [{check:"actual-proxy-acceptance",status:"UNKNOWN",suggestion:"用独立客户端执行 accept；尚未验收"}]' <<<"$checks")
    fi
    jq '{checks:(. + [{check:"SSH/firewall/panel-login",status:"UNKNOWN",suggestion:"人工验证 SSH、恢复通道、防火墙及 S-UI 登录"}]),readonly:true}' <<<"$checks"
    return "$failures"
}
