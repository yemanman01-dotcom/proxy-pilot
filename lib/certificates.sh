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
    cat "$ROOT/cert-stage/fullchain.pem" | atomic "$dest/fullchain.pem"
    cat "$ROOT/cert-stage/key.pem" | atomic "$dest/key.pem"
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
cert_issue() {
    local exe domain home stage hook
    exe=$(cfg '.acme.executable'); domain=$(cfg '.domains.proxy')
    home=$ROOT/acme; stage=$ROOT/cert-stage
    [[ -f $exe && -x $exe ]] || die '请先安装固定版本 acme.sh 并配置 executable'
    if [[ -e $stage/fullchain.pem ]]; then
        validate_pair "$stage"
    else
        # Only the name of CF_Token is known here. Its value is never read.
        local zone
        zone=$(jq -r '.cloudflare.zone_id // empty' <<<"$CONFIG")
        if [[ -n $zone ]]; then export CF_Zone_ID=$zone; fi
        run "$exe" --home "$home" --register-account --server letsencrypt -m "$(cfg '.acme.email')" >/dev/null
        RUN_TIMEOUT=900 run "$exe" --home "$home" --issue --server letsencrypt --dns dns_cf -d "$domain" --keylength ec-384 >/dev/null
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
    for suffix in service timer; do cat "$WORK/$suffix" | atomic "/etc/systemd/system/$name.$suffix" 644; done
    run systemctl daemon-reload >/dev/null
    run systemctl enable --now "$name.timer" >/dev/null
}
