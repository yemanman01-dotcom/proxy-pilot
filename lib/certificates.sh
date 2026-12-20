#!/usr/bin/env bash
validate_pair() {
    local chain=$1/fullchain.pem key=$1/key.pem leaf cert_public key_public count
    [[ -f $chain && -f $key ]] || die '证书或密钥缺失'
    count=$(grep -c '^-----BEGIN CERTIFICATE-----' "$chain")
    [[ $count -ge 2 ]] || die '需要叶证书和完整中间证书链'
    new_work
    leaf=$(mktemp "$WORK/leaf-XXXXXX")
    run openssl x509 -in "$chain" -out "$leaf"
    run openssl verify -purpose sslserver -verify_hostname "$(cfg '.domains.proxy')" -untrusted "$chain" "$leaf" >/dev/null
    run openssl x509 -in "$chain" -noout -checkend 604800 >/dev/null
    cert_public=$(run openssl x509 -in "$chain" -pubkey -noout)
    key_public=$(run openssl pkey -in "$key" -pubout)
    [[ $cert_public == "$key_public" ]] || die '证书与私钥不匹配'
}
switch_link() {
    local target=$1 link=$2 temporary=$2.next-$$
    [[ ! -e $temporary && ! -L $temporary ]] || die '证书临时链接已存在'
    ln -s -- "$target" "$temporary"
    # GNU -T / BSD -h replace the link itself rather than its directory target.
    if [[ $(uname -s) == Darwin ]]; then mv -fh -- "$temporary" "$link"; else mv -fT -- "$temporary" "$link"; fi
}
cert_deploy() {
    managed
    validate_pair "$ROOT/cert-stage"
    local old='' generation dest
    if [[ -L $ROOT/cert/current ]]; then old=$(readlink "$ROOT/cert/current"); fi
    [[ ! -e $ROOT/cert/current || -L $ROOT/cert/current ]] || die 'current 必须为纳管证书链接'
    generation="generations/$(run openssl rand -hex 16)"
    dest=$ROOT/cert/$generation
    mkdir -p "$dest"
    atomic "$dest/fullchain.pem" <"$ROOT/cert-stage/fullchain.pem"
    atomic "$dest/key.pem" <"$ROOT/cert-stage/key.pem"
    validate_pair "$dest"
    switch_link "$generation" "$ROOT/cert/current"
    if [[ -n $old ]]; then printf '%s\n' "$old" | atomic "$ROOT/cert/previous-generation"; fi
    if [[ -e $ROOT/cert/.live ]]; then
        # A separate process gives failed restart/probe a catchable exit status.
        local restarted=0
        if timeout 180 docker compose --project-name "$PROJECT" --project-directory "$ROOT" -f "$ROOT/compose.yaml" restart s-ui >/dev/null 2>&1; then restarted=1; fi
        if [[ $restarted == 0 ]] || ! check_action proxy_tls; then
            invalidate
            if [[ -n $old ]]; then switch_link "$old" "$ROOT/cert/current"; fi
            die '证书重载失败；已恢复旧文件，撤销 .live 并保留失败版本；请人工恢复'
        fi
    fi
}
http_challenge_check() {
    local domain=$1 webroot=$2 probe expected body=''
    probe=$(mktemp "$webroot/.well-known/acme-challenge/proxypilot-check-XXXXXX") ||
        die 'HTTP-01 验证目录缺失或不可写'
    expected=${probe##*/}
    printf '%s' "$expected" >"$probe"
    chmod 644 "$probe"
    body=$(curl -qfsS --noproxy '*' --connect-timeout 5 --max-time 10 \
        --resolve "$domain:80:127.0.0.1" "http://$domain/.well-known/acme-challenge/$expected" 2>/dev/null) || body=''
    unlink "$probe"
    [[ $body == "$expected" ]] || die 'HTTP-01 本机验证失败：Caddy 未在 TCP 80 提供代理域名的验证文件'
}
cert_issue() {
    local exe domain home stage hook zone
    local -a challenge_args
    exe=$(cfg '.acme.executable'); domain=$(cfg '.domains.proxy')
    home=$ROOT/acme; stage=$ROOT/cert-stage
    [[ -f $exe && -x $exe ]] || die '请先安装固定版本 acme.sh 并配置 executable'
    if [[ -e $stage/fullchain.pem ]]; then
        validate_pair "$stage"
    else
        if [[ $(cfg '.acme.challenge // "dns-01"') == http-01 ]]; then
            challenge_args=(--webroot "$ROOT/caddy/acme-webroot")
            http_challenge_check "$domain" "$ROOT/caddy/acme-webroot"
        else
            # Legacy DNS-01 deployments continue using acme.sh and its saved credentials.
            zone=$(jq -r '.cloudflare.zone_id // empty' <<<"$CONFIG")
            if [[ -n $zone ]]; then export CF_Zone_ID=$zone; fi
            challenge_args=(--dns dns_cf)
        fi
        RUN_CONTEXT='注册 ACME 账户' run "$exe" --home "$home" --register-account \
            --server letsencrypt -m "$(cfg '.acme.email')" >/dev/null
        RUN_TIMEOUT=900 RUN_CONTEXT='签发代理证书，请核对代理域名和公网 TCP 80（HTTP-01）或 DNS 权限（旧版 DNS-01）' \
            run "$exe" --home "$home" --issue --server letsencrypt "${challenge_args[@]}" -d "$domain" --keylength ec-384 >/dev/null
    fi
    # Paths have been restricted to shell-safe characters by configuration validation.
    hook="$ROOT/runtime/proxypilot --config $ROOT/deployment.json cert-deploy"
    run "$exe" --home "$home" --install-cert -d "$domain" --ecc --key-file "$stage/key.pem" \
        --fullchain-file "$stage/fullchain.pem" --reloadcmd "$hook" >/dev/null
    validate_pair "$ROOT/cert/current"
    install_timer
}
install_timer() {
    local name=$PROJECT-acme-renew suffix target
    new_work
    cat >"$WORK/service" <<EOF
[Unit]
Description=ProxyPilot ACME renewal
After=docker.service network-online.target
[Service]
Type=oneshot
UMask=0077
ExecStart=$(cfg '.acme.executable') --home $ROOT/acme --cron
EOF
    cat >"$WORK/timer" <<'EOF'
[Unit]
Description=ProxyPilot renewal timer
[Timer]
OnCalendar=daily
RandomizedDelaySec=3600
Persistent=true
[Install]
WantedBy=timers.target
EOF
    for suffix in service timer; do
        target=/etc/systemd/system/$name.$suffix
        if [[ -e $target ]]; then cmp -s "$target" "$WORK/$suffix" || die '已有不同的续期 unit；不覆盖'; fi
    done
    for suffix in service timer; do atomic "/etc/systemd/system/$name.$suffix" 644 <"$WORK/$suffix"; done
    run systemctl daemon-reload >/dev/null
    run systemctl enable --now "$name.timer" >/dev/null
}
