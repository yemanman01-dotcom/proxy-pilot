#!/usr/bin/env bash
# Runs on Bash 3.2+; production executes on Ubuntu. No Python test dependency.
# Shell snippets are intentionally interpreted by the isolated test harness.
# shellcheck disable=SC2016
set -Eeuo pipefail
umask 077
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
export REPO
fail() { printf 'ASSERT %s\n' "$*" >&2; exit 1; }
expect_fail() { if "$@" >"$CASE/error" 2>&1; then fail 'expected failure'; fi; }
harness() {
    bash -Eeuo pipefail -c '
        PILOT_HOME=$REPO; export PILOT_HOME
        source "$REPO/lib/core.sh"
        load_config "$CASE/config.json"
        preflight() { :; }
        eval "$1"
    ' bash "$1"
}
fixture() {
    mkdir -p "$CASE/deploy" "$CASE/bin"
    printf '[]\n' >"$CASE/networks"
    : >"$CASE/calls"
    jq --arg root "$CASE/deploy" '.host.install_dir=$root' "$REPO/config/deployment.example.yaml" >"$CASE/config.json"
    local tool
    for tool in docker systemctl curl openssl cp ip getent dig ss acme.sh; do ln -s "$REPO/tests/helpers/fake-tool" "$CASE/bin/$tool"; done
    if ! command -v flock >/dev/null; then ln -s "$REPO/tests/helpers/flock.pl" "$CASE/bin/flock"; fi
    export PATH="$CASE/bin:$PATH"
}
managed_fixture() {
    harness '
        for d in db cert caddy/conf caddy/data caddy/config acme state backups cert-stage; do mkdir -p "$ROOT/$d"; done
        printf "%s\n" "$CONFIG" | atomic "$ROOT/deployment.json"
        render_compose | atomic "$ROOT/compose.yaml"
        caddy_config | atomic "$ROOT/caddy/conf/Caddyfile"
        mark publish
        printf "old database" >"$ROOT/db/s-ui.db"
    '
    cp "$TLS/fullchain.pem" "$TLS/key.pem" "$CASE/deploy/cert-stage/"
    harness cert_deploy
}
test_config() {
    bash "$REPO/proxypilot" --config "$CASE/config.json" validate
    local expression
    for expression in '.images.sui="repo:latest"' '.network.caddy_ip="172.29.84.130"' \
        '.network.subnet="172.29.84.1/24"' '.network.gateway="999.0.0.1"' \
        '.network.dynamic_range="172.29.85.128/25"' '.ports.panel_loopback=8443' '.ports.proxy_tcp=65536' '.ports.proxy_tcp=18443' '.ports.proxy_range="tcp"|.host.ssh_port=31000' \
        '.ports.proxy_range="tcp+udp"|.ports.panel_loopback=30000' '.ports.proxy_range="udp"' '.host.public_ipv4="invalid"' \
        '.domains.panel="bad.example.com\nmalicious"' '.acme.executable="/tmp/a;bad"' '.host.install_dir += "\n"' \
        '.host.install_dir="/opt/../tmp"' '.domains.proxy=.domains.panel'; do
        jq "$expression" "$CASE/config.json" >"$CASE/bad.json"
        expect_fail bash "$REPO/proxypilot" --config "$CASE/bad.json" validate
    done
    expect_fail bash "$REPO/proxypilot" --config "$CASE/config.json" backup --image invalid
    [[ ! -e $CASE/deploy/.proxypilot.lock ]] || fail 'invalid command created a lock'
}
test_uninstall() {
    # shellcheck source=uninstall.sh
    source "$REPO/uninstall.sh"
    local root=$CASE/deploy base=$CASE/setup units=$CASE/units lock_path=$CASE/setup.lock
    mkdir "$base" "$units" "$root/state"
    printf '%s\n' proxypilot-bootstrap-v1 >"$base/.proxypilot-bootstrap"
    printf '%s\n' '{"owner":"proxypilot","project":"proxypilot","phase":"cert"}' >"$root/state/install.json"
    cp "$CASE/config.json" "$base/plan.json"
    cp "$CASE/config.json" "$root/deployment.json"
    harness 'render_compose' >"$root/compose.yaml"
    echo 'synthetic retained database' >"$root/data"
    printf '%s\n' '[Unit]' 'Description=ProxyPilot renewal timer' >"$units/proxypilot-acme-renew.timer"
    # Uninstall checks that docker exists before calling the timeout substitute.
    # shellcheck disable=SC2317
    docker() { :; }
    timeout() {
        shift
        case "$1 $2" in
            'docker ps') printf 'container-one\n';;
            'docker inspect')
                local working_dir=$root
                if [[ -f $CASE/foreign ]]; then working_dir=$CASE/foreign-project; fi
                jq -n --arg dir "$working_dir" '[{Config:{Labels:{
                    "com.docker.compose.project.working_dir":$dir,
                    "com.docker.compose.project.config_files":($dir+"/compose.yaml"),
                    "com.docker.compose.service":"s-ui"}}}]';;
            'docker network')
                case "$3" in
                    ls) printf 'network-one proxypilot_backend\n';;
                    inspect) printf '%s\n' '[{"Labels":{"com.docker.compose.project":"proxypilot","com.docker.compose.network":"backend"},"Containers":{"container-one":{}}}]';;
                    rm) echo "$*" >>"$CASE/uninstall-actions";;
                esac;;
            'docker stop'|'docker rm'|'systemctl disable'|'systemctl daemon-reload') echo "$*" >>"$CASE/uninstall-actions";;
            *) return 99;;
        esac
    }
    (uninstall_wizard "$base" "$root" "$units" "$CASE" "$lock_path") <<<""
    [[ ! -e $CASE/uninstall-actions ]] || fail 'cancelled uninstall performed mutations'
    touch "$CASE/foreign"
    if (uninstall_wizard "$base" "$root" "$units" "$CASE" "$lock_path") <<<uninstall; then fail 'foreign resources accepted'; fi
    [[ -f $root/data && ! -e $CASE/uninstall-actions ]] || fail 'foreign check altered resources'
    rm "$CASE/foreign"
    (uninstall_wizard "$base" "$root" "$units" "$CASE" "$lock_path") <<<uninstall
    [[ ! -e $root && ! -e $base && ! -e $units/proxypilot-acme-renew.timer ]] || fail 'uninstall left active state'
    local archive
    archive=$(find "$CASE" -maxdepth 1 -type d -name 'proxypilot-archive.*')
    grep -qx 'synthetic retained database' "$archive/deployment/data"
    [[ -f $archive/setup/plan.json && -f $archive/proxypilot-acme-renew.timer ]] || fail 'missing archived plan or timer'
    grep -Fxq 'docker rm container-one' "$CASE/uninstall-actions"
    grep -Fxq 'docker network rm network-one' "$CASE/uninstall-actions"
    (uninstall_wizard "$base" "$root" "$units" "$CASE" "$lock_path") </dev/null
    # Restore only the deployment tree to simulate a removed setup directory.
    mv -- "$archive/deployment" "$root"
    printf '%s\n' '{}' >"$root/compose.yaml"
    : >"$CASE/uninstall-actions"
    if (uninstall_wizard "$base" "$root" "$units" "$CASE" "$lock_path") <<<uninstall; then fail 'unexpected Compose accepted with missing plan'; fi
    [[ ! -s $CASE/uninstall-actions && -f $root/data ]] || fail 'uninstall touched unverified deployment'
    harness 'render_compose' >"$root/compose.yaml"
    (uninstall_wizard "$base" "$root" "$units" "$CASE" "$lock_path") <<<uninstall
    [[ ! -e $root && ! -e $base ]] || fail 'orphaned installation left active paths'
    grep -xq 'synthetic retained database' "$CASE"/proxypilot-archive.*/deployment/data
}
test_orphaned_install() {
    # shellcheck source=install.sh
    source "$REPO/install.sh"
    local root=$CASE/deploy base=$CASE/missing-setup src=$REPO
    jq --arg exe "$CASE/bin/acme.sh" '.acme.executable=$exe' "$CASE/config.json" >"$CASE/new"
    mv -- "$CASE/new" "$CASE/config.json"
    managed_fixture
    harness 'mark cert'
    [[ $(installed_phase "$base/plan.json") == cert ]] || fail 'could not identify existing installation'
    [[ ! -e $base ]] || fail 'read-only recovery recreated setup directory'
    unlink "$CASE/bin/acme.sh"
    if (installed_phase "$base/plan.json"); then fail 'resumed without recorded ACME executable'; fi
    harness 'mark publish'
    [[ $(installed_phase "$base/plan.json") == publish ]] || fail 'could not inspect published install'
    printf '%s\n' '{}' >"$root/compose.yaml"
    if (installed_phase "$base/plan.json"); then fail 'accepted mismatched Compose'; fi
}
test_retry() {
    # shellcheck source=install.sh
    source "$REPO/install.sh"
    local base=$CASE/setup root=$CASE/deploy profile=$CASE/setup/plan.json
    mkdir -p "$base/cli"
    echo proxypilot-bootstrap-v1 >"$base/.proxypilot-bootstrap"
    touch "$root/.proxypilot.lock" "$base/cli/old"
    jq '.ports.proxy_range="tcp+udp"' "$CASE/config.json" >"$profile"
    expect_fail retry_plan <<<1
    expect_fail retry_plan <<<""
    mkdir "$root/db"
    expect_fail retry_plan <<<2
    rmdir "$root/db"
    [[ -f $profile && -f $base/cli/old ]] || fail 'unsafe restart'
    retry_plan <<<2
    [[ ! -e $profile && ! -e $base/cli && -f $root/.proxypilot.lock ]] || fail 'old plan still active'
    local saved
    saved=$(find "$base" -name plan.json)
    [[ -f ${saved%/*}/cli/old ]] || fail 'prior tools lost'
    jq -e '.ports.proxy_range=="tcp+udp"' "$saved" >/dev/null
    retry_plan </dev/null
    cp "$CASE/config.json" "$profile"
    mkdir "$base/cli"
    retry_plan <<<1
    cmp "$CASE/config.json" "$profile"
    [[ ! -e $base/cli ]] || fail 'stale tools retained'
    retry_plan <<<2
    [[ ! -e $profile ]] || fail 'compatible plan not reset'
}
# Intentionally test the credential scope of the certificate subshell.
# shellcheck disable=SC2031
test_token_guide() {
    # shellcheck source=install.sh
    source "$REPO/install.sh"
    local root=$CASE/deploy profile=$CASE/config.json
    unset CF_Token
    systemd-ask-password() {
        [[ $1 == --timeout=0 && $2 == --echo=no ]] || exit 3
        echo prompted >>"$CASE/prompts"
        if [[ -f $CASE/empty ]]; then return 0; fi
        echo TEST_INPUT_ONLY
    }
    stage() {
        [[ $1 == cert ]] || exit 4
        if [[ $(field '.acme.challenge // "dns-01"') == http-01 || -f $root/cert-stage/fullchain.pem ]]; then
            [[ ! -v CF_Token ]] || exit 5
        else
            [[ $CF_Token == TEST_INPUT_ONLY ]] || exit 6
        fi
        echo issued >>"$CASE/stages"
    }
    certificate_setup >"$CASE/http-guide" 2>&1
    [[ ! -e $CASE/prompts ]] || fail 'HTTP-01 requested a credential'
    grep -Fq 'HTTP-01' "$CASE/http-guide"
    jq 'del(.acme.challenge)' "$profile" >"$CASE/legacy.json"
    profile=$CASE/legacy.json
    touch "$CASE/empty"
    expect_fail certificate_setup
    [[ $(wc -l <"$CASE/stages") -eq 1 ]] || fail 'issued without input'
    rm "$CASE/empty"
    certificate_setup >"$CASE/guide" 2>&1
    grep -Fq '特定区域 → example.com' "$CASE/guide"
    grep -Fq 'https://dash.cloudflare.com/profile/api-tokens?permissionGroupKeys=' "$CASE/guide"
    if grep -q TEST_INPUT_ONLY "$CASE/guide" || [[ -v CF_Token ]]; then fail 'credential escaped scope'; fi
    mkdir "$root/cert-stage"
    touch "$root/cert-stage/fullchain.pem"
    certificate_setup
    [[ $(wc -l <"$CASE/prompts") -eq 2 && $(wc -l <"$CASE/stages") -eq 3 ]] || fail 'unexpected credential prompt'
}
test_wizard() {
    # shellcheck source=install.sh
    source "$REPO/install.sh"
    local base=$CASE cli=$REPO/proxypilot profile=$CASE/plan.json
    cp "$CASE/config.json" "$CASE/deployment.json"
    docker() { echo "$4" >>"$CASE/images"; printf 'Digest: sha256:%064d\n' 1; }
    printf '%s\n' 192.0.2.10 demo.test '' '' '' ops@demo.test 2222 12095 '' '' >"$CASE/input"
    if (cat "$CASE/input"; echo no) | bash -c 'source "$REPO/install.sh"; base=$CASE; cli=$REPO/proxypilot; profile=$CASE/plan.json; docker() { printf "Digest: sha256:%064d\n" 1; }; plan'; then fail 'cancel ignored'; fi
    [[ ! -e $profile ]] || fail 'cancel saved plan'
    echo yes >>"$CASE/input"
    plan <"$CASE/input"
    grep -qx 'alireza7/s-ui:latest' "$CASE/images"
    grep -qx 'caddy:latest' "$CASE/images"
    image_ref caddy <<<2.8 >/dev/null
    grep -qx 'caddy:2.8' "$CASE/images"
    docker() { return 1; }
    curl() {
        [[ ${!#} == https://hub.docker.com/v2/repositories/library/caddy/tags/latest ]] || return 1
        printf '{"name":"latest","digest":"sha256:%064d"}\n' 2
    }
    [[ $(image_ref caddy <<<latest) == "caddy@sha256:$(printf '%064d' 2)" ]] || fail 'Docker Hub fallback'
    unset -f docker curl
    cp "$profile" "$CASE/config.json"
    harness 'lock; prepare; managed'
    jq -e '.services["s-ui"].ports == ["127.0.0.1:12095:2095/tcp","0.0.0.0:8443:8443/tcp"]' "$CASE/deploy/compose.yaml" >/dev/null
    harness 'run() { echo "LISTEN 0 10 *:30000 *:*"; }; port_check'
    jq '.host.public_ipv4="192.0.2.11"' "$profile" >"$CASE/config.json"
    expect_fail harness dns_check
    grep -q 'domains.panel' "$CASE/error" || fail 'missing DNS field'
}
test_bindings() {
    jq -n '
        def entry($p;$proto;$host):
            {key:(($p|tostring)+"/"+$proto),value:[{HostIp:$host,HostPort:($p|tostring)}]};
        def service($name;$ports):
            {Config:{Labels:{"com.docker.compose.service":$name}},HostConfig:{PortBindings:($ports|from_entries)}};
        [service("caddy";[entry((80,443);"tcp";"0.0.0.0")]),
         service("s-ui";[entry(2095;"tcp";"127.0.0.1"),entry(8443;"tcp";"0.0.0.0")])]' >"$CASE/bindings"
    harness 'run() { cat "$CASE/bindings"; }; port_bindings'
    jq '.[1].HostConfig.PortBindings["30500/udp"]=[{HostIp:"0.0.0.0",HostPort:"30500"}]' "$CASE/bindings" >"$CASE/missing"
    expect_fail harness 'run() { cat "$CASE/missing"; }; port_bindings'
    harness 'CONFIG=$(jq "del(.ports.proxy_range)" <<<"$CONFIG"); render_compose' |
        jq -e '.services["s-ui"].ports | length == 2' >/dev/null
}
test_prepare() {
    harness 'lock; prepare; prepare; managed'
    [[ -x $CASE/deploy/runtime/proxypilot ]] || fail 'runtime missing'
    bash "$CASE/deploy/runtime/proxypilot" --config "$CASE/deploy/deployment.json" validate
    [[ -z $(find "$CASE/deploy/runtime" -name '*.py') ]] || fail 'Python deployed'
    jq -e '.services["s-ui"].ports == ["127.0.0.1:2095:2095/tcp","0.0.0.0:8443:8443/tcp"]' "$CASE/deploy/compose.yaml" >/dev/null
}
test_foreign() {
    printf keep >"$CASE/deploy/foreign"
    expect_fail harness 'lock; prepare'
    [[ $(cat "$CASE/deploy/foreign") == keep && ! -e $CASE/deploy/deployment.json ]] || fail 'foreign data overwritten'
}
test_dns() {
    harness dns_check
    touch "$CASE/dns-aaaa"
    expect_fail harness dns_check
}
test_install_stages() {
    jq --arg exe "$CASE/bin/acme.sh" '.acme.executable=$exe' "$CASE/config.json" >"$CASE/new"
    mv "$CASE/new" "$CASE/config.json"
    harness prepare
    printf 503 >"$CASE/http-code"
    harness 'install web "" 0 0'
    # Systemd unit installation is replaced; ACME argv, staging and the actual
    # installed Bash callback are exercised without writing host units.
    touch "$CASE/unreachable-challenge"
    expect_fail harness 'install_timer() { :; }; install cert "" 0 0'
    grep -q 'HTTP-01 本机验证失败' "$CASE/error"
    if grep -q 'acme.sh .*--issue' "$CASE/calls"; then fail 'issued before validating Caddy route'; fi
    [[ $(jq -r '.phase' "$CASE/deploy/state/install.json") == web ]] || fail 'failed route check advanced stage'
    rm "$CASE/unreachable-challenge"
    harness 'install_timer() { :; }; install cert "" 0 0'
    [[ -z $(find "$CASE/deploy/caddy/acme-webroot" -type f) ]] || fail 'challenge probe left behind'
    grep -Fq './caddy/acme-webroot:/srv/acme:ro' "$CASE/deploy/compose.yaml"
    # Simulate port publication failure after successful cert issuance.
    printf '%s\n' 'bind test-only-private-value:8443: address already in use' >"$CASE/panel-start-error"
    expect_fail harness 'install panel "" 0 0'
    grep -q '端口已被占用' "$CASE/error" || fail 'missing panel start diagnosis'
    if grep -q 'test-only-private-value' "$CASE/error"; then fail 'raw Docker error exposed'; fi
    [[ $(jq -r '.phase' "$CASE/deploy/state/install.json") == cert ]] || fail 'failed panel run advanced stage'
    echo 'test-only-private-value' >"$CASE/panel-start-error"
    expect_fail harness 'install panel "" 0 0'
    grep -q '启动 S-UI 容器失败（退出码 1）' "$CASE/error" || fail 'missing fallback diagnosis'
    if grep -q 'test-only-private-value' "$CASE/error"; then fail 'raw Docker error exposed'; fi
    rm "$CASE/panel-start-error"
    rm "$CASE/http-code"
    printf '%s' 'http://127.0.0.1:2095/app/login' >"$CASE/panel-redirect"
    harness 'install panel "" 0 0'
    rm "$CASE/panel-redirect"
    expect_fail harness 'install publish "" 0 0'
    touch "$CASE/admin-api-unreachable"
    expect_fail harness 'install publish "" 0 0 1'
    grep -Fq '登录 API 连接失败或超时' "$CASE/error"
    rm "$CASE/admin-api-unreachable"
    touch "$CASE/admin-api-bad-response"
    expect_fail harness 'install publish "" 0 0 1'
    grep -Fq '登录 API 响应格式不兼容' "$CASE/error"
    rm "$CASE/admin-api-bad-response"
    touch "$CASE/admin-no-login"
    expect_fail harness 'install publish "" 0 0 1'
    if grep -q 'caddy reload' "$CASE/calls"; then fail 'panel published without administrator verification'; fi
    rm "$CASE/admin-no-login"
    touch "$CASE/caddy-validate-timeout"
    expect_fail harness 'install publish "" 0 0 1'
    grep -Fq '校验 HTTPS 反向代理配置超时' "$CASE/error"
    [[ $(jq -r '.phase' "$CASE/deploy/state/install.json") == panel ]] || fail 'validation timeout advanced stage'
    rm "$CASE/caddy-validate-timeout"
    harness 'install publish "" 0 0 1'
    [[ $(grep -c '/api/changePass' "$CASE/calls") -eq 1 ]] || fail 'retry reset the initial password'
    jq -e '.source=="verified-s-ui-login" and .default_credentials_changed and (.trusted_proxy_exact|not)' "$CASE/deploy/state/panel-confirmation.json" >/dev/null
    jq -e '.panel_auth == "s-ui"' "$CASE/deploy/state/install.json" >/dev/null
    if grep -q basic_auth "$CASE/deploy/caddy/conf/Caddyfile"; then fail 'direct panel requires Caddy credentials'; fi
    [[ $(jq -r '.phase' "$CASE/deploy/state/install.json") == publish ]] || fail 'phases incomplete'
    [[ -e $CASE/deploy/caddy/conf/Caddyfile.previous ]] || fail 'previous Caddy config missing'
    ! grep -q 'restart s-ui' "$CASE/calls" || fail 'initial issuance restarted S-UI'
    grep -q 'acme.sh .*--issue .*--webroot' "$CASE/calls" || fail 'HTTP-01 issuance not invoked'
    grep -Fq 'http://us.example.com {' "$CASE/deploy/caddy/conf/Caddyfile" || fail 'publish removed renewal route'
}
test_panel_redirect() {
    local url=http://127.0.0.1:2095/app/
    harness "panel_http_check '$url'"
    printf '%s/login' https://example.test/app >"$CASE/panel-redirect"
    expect_fail harness "panel_http_check '$url'"
    if grep -Fq example.test "$CASE/curl-input"; then fail 'external redirect followed'; fi
    printf '%slogin' "$url" >"$CASE/panel-redirect"
    printf 307 >"$CASE/login-code"
    expect_fail harness "panel_http_check '$url'"
    printf 200 >"$CASE/login-code"
    harness "panel_http_check '$url'"
    grep -Fq '/app/login"' "$CASE/curl-input"
}
test_phase_guard() {
    managed_fixture
    expect_fail harness 'lock; install web "" 0 0'
    ! grep -q 'up -d' "$CASE/calls" || fail 'published service reset'
}
test_lock() {
    harness 'lock; printf ready >"$CASE/ready"; while [[ ! -e $CASE/release ]]; do sleep 0.05; done' &
    local holder=$!
    while [[ ! -e $CASE/ready ]]; do sleep 0.05; done
    expect_fail harness lock
    touch "$CASE/release"
    wait "$holder"
    if [[ $(uname -s) == Darwin ]]; then
        # macOS /dev/fd reports a synthetic device number. Test real inherited
        # locking here; Linux also exercises the production inode/device guard.
        harness 'lock; bash -Eeuo pipefail -c '\''flock -n 9'\'''
    else
        harness 'lock; bash -Eeuo pipefail -c '\''PILOT_HOME=$REPO; source "$REPO/lib/core.sh"; load_config "$CASE/config.json"; lock'\'''
    fi
}
test_network() {
    printf '[{"Labels":{},"IPAM":{"Config":[{"Subnet":"172.29.84.0/24"}]}}]' >"$CASE/networks"
    expect_fail harness 'network_check 0'
    jq '.[0].Labels={"com.docker.compose.project":"proxypilot","com.docker.compose.network":"backend"}' "$CASE/networks" >"$CASE/new"
    mv "$CASE/new" "$CASE/networks"
    expect_fail harness 'network_check 1'
    jq '.[0].IPAM.Config[0] += {Gateway:"172.29.84.1",IPRange:"172.29.84.128/25"}' "$CASE/networks" >"$CASE/new"
    mv "$CASE/new" "$CASE/networks"
    harness 'network_existing'
}
test_backup_rollback() {
    managed_fixture
    bash "$REPO/proxypilot" --config "$CASE/config.json" backup
    find "$CASE/deploy/backups" -mindepth 1 -maxdepth 1 -exec basename {} \; >"$CASE/backup-id"
    printf 'migrated database' >"$CASE/deploy/db/s-ui.db"
    jq '.images.sui |= sub("0000$";"1111")' "$CASE/deploy/deployment.json" >"$CASE/new"
    mv "$CASE/new" "$CASE/deploy/deployment.json"
    cp "$CASE/deploy/deployment.json" "$CASE/config.json"
    harness 'render_compose | atomic "$ROOT/compose.yaml"; lock; rollback "$ROOT/backups/$(cat "$CASE/backup-id")"'
    [[ $(cat "$CASE/deploy/db/s-ui.db") == 'old database' ]] || fail 'database not restored'
    [[ ! -e $CASE/deploy/cert/.live ]] || fail 'stale live restored'
    grep -q -- '--force-recreate' "$CASE/calls" || fail 'containers not recreated'
}
test_backup_tamper() {
    managed_fixture
    harness 'snapshot_stopped; printf "%s" "$BACKUP_ID" >"$CASE/backup-id"'
    printf tamper >"$CASE/deploy/backups/$(cat "$CASE/backup-id")/payload/db/s-ui.db"
    : >"$CASE/calls"
    expect_fail harness 'lock; rollback "$ROOT/backups/$(cat "$CASE/backup-id")"'
    ! grep -q 'systemctl stop\|compose .* stop' "$CASE/calls" || fail 'stopped before backup verification'
}
test_backup_failure() {
    managed_fixture
    touch "$CASE/fail-copy"
    expect_fail harness 'lock; backup'
    grep -q 'up -d --no-deps caddy s-ui' "$CASE/calls" || fail 'services not resumed'
    grep -q 'systemctl start proxypilot-acme-renew.timer' "$CASE/calls" || fail 'timer not resumed'
}
test_external_link() {
    managed_fixture
    ln -s /etc/passwd "$CASE/deploy/db/leak"
    expect_fail harness snapshot_stopped
}
test_upgrade_failure() {
    managed_fixture
    touch "$CASE/fail-config"
    expect_fail harness 'lock; doctor() { :; }; upgrade sui "alireza7/s-ui@sha256:1111111111111111111111111111111111111111111111111111111111111111"'
    ! grep -q 'up -d' "$CASE/calls" || fail 'failed upgrade resumed'
    [[ -n $(find "$CASE/deploy/backups" -name manifest.json) ]] || fail 'backup missing'
    [[ $(jq -r '.phase' "$CASE/deploy/state/install.json") == publish ]] || fail 'state lost'
}
test_upgrade_success() {
    managed_fixture
    printf '{}' >"$CASE/deploy/cert/.live"
    harness 'lock; doctor() { :; }; upgrade sui "alireza7/s-ui@sha256:1111111111111111111111111111111111111111111111111111111111111111"'
    [[ $(jq -r '.status' "$CASE/deploy/state/operation.json") == awaiting-acceptance ]] || fail 'upgrade state wrong'
    [[ ! -e $CASE/deploy/cert/.live ]] || fail 'upgrade retained old acceptance'
    grep -q -- '--force-recreate' "$CASE/calls" || fail 'upgrade did not recreate'
    grep -q 'systemctl start proxypilot-acme-renew.timer' "$CASE/calls" || fail 'upgrade did not resume timer'
}
test_certificates() {
    managed_fixture
    ! grep -q 'restart' "$CASE/calls" || fail 'first certificate restarted S-UI'
    local previous
    previous=$(readlink "$CASE/deploy/cert/current")
    printf '{}' >"$CASE/deploy/cert/.live"
    touch "$CASE/fail-restart"
    expect_fail harness 'lock; cert_deploy'
    [[ $(readlink "$CASE/deploy/cert/current") == "$previous" && ! -e $CASE/deploy/cert/.live ]] || fail 'failed certificate not restored'
    [[ $(grep -c 'restart s-ui' "$CASE/calls") == 1 ]] || fail 'repeated restart'
    cp "$TLS/ca.key" "$CASE/deploy/cert-stage/key.pem"
    expect_fail harness 'validate_pair "$ROOT/cert-stage"'
    expect_fail harness 'CONFIG=$(jq '\''.domains.proxy="wrong.example.com"'\'' <<<"$CONFIG"); validate_pair "$ROOT/cert/current"'
}
test_doctor_readonly() {
    managed_fixture
    harness 'files_manifest "$ROOT"' >"$CASE/before"
    expect_fail bash "$REPO/proxypilot" --config "$CASE/config.json" doctor
    jq -e '.readonly == true and any(.checks[]; .status == "UNKNOWN")' "$CASE/error" >/dev/null
    harness 'files_manifest "$ROOT"' >"$CASE/after"
    cmp "$CASE/before" "$CASE/after"
    ! grep -Eq ' (up|stop|restart|pull|enable) ' "$CASE/calls" || fail 'doctor mutated services'
}
test_accept() {
    managed_fixture
    jq -n '{proxy:"socks5h://127.0.0.1:1080",panel_basic:"operator:placeholder-password",
        subscription_url:"https://sub.example.com/sub/placeholder"}' >"$CASE/credentials"
    bash "$REPO/proxypilot" --config "$CASE/config.json" accept --credentials-file "$CASE/credentials"
    [[ -f $CASE/deploy/cert/.live ]] || fail 'acceptance missing'
    ! grep -q 'placeholder-password' "$CASE/calls" || fail 'secret in argv'
    grep -q -- '--noproxy  ' "$CASE/calls" || fail 'proxy bypass not disabled'
    harness 'mark publish s-ui'
    touch "$CASE/expected-password"
    jq 'del(.panel_basic)' "$CASE/credentials" >"$CASE/direct-credentials"
    harness 'lock; accept "$CASE/direct-credentials"'
    [[ -f $CASE/deploy/cert/.live ]] || fail 'acceptance with S-UI only missing'
    touch "$CASE/fail-curl"
    expect_fail harness 'lock; accept "$CASE/credentials"'
    [[ ! -e $CASE/deploy/cert/.live ]] || fail 'stale live after failed probe'
    ! grep -q DO_NOT_LEAK "$CASE/error" || fail 'error leaked'
    chmod 644 "$CASE/credentials"
    expect_fail harness 'private_file "$CASE/credentials"'
}
test_mutated_compose() {
    managed_fixture
    printf 'manual edit' >"$CASE/deploy/compose.yaml"
    expect_fail harness 'lock; backup'
    [[ $(cat "$CASE/deploy/compose.yaml") == 'manual edit' ]] || fail 'manual edit overwritten'
}
if [[ ${1:-} == --case ]]; then
    CASE=$2; export CASE
    fixture
    "$3"
    exit
fi
for tool in jq openssl timeout sha256sum realpath; do command -v "$tool" >/dev/null || fail "missing $tool"; done
REAL_OPENSSL=$(command -v openssl); REAL_CP=$(command -v cp); export REAL_OPENSSL REAL_CP
SUITE=$(mktemp -d)
SUITE=$(cd "$SUITE" && pwd -P)
trap 'rm -rf -- "$SUITE"' EXIT
TLS=$SUITE/tls; export TLS
mkdir "$TLS"
"$REAL_OPENSSL" req -x509 -newkey ec -pkeyopt ec_paramgen_curve:secp384r1 -nodes -keyout "$TLS/ca.key" -out "$TLS/ca.pem" -days 30 \
    -subj /CN=ProxyPilot-Test-Root -addext basicConstraints=critical,CA:TRUE >/dev/null 2>&1
"$REAL_OPENSSL" req -new -newkey ec -pkeyopt ec_paramgen_curve:secp384r1 -nodes -keyout "$TLS/key.pem" -out "$TLS/leaf.csr" -subj /CN=us.example.com >/dev/null 2>&1
printf 'subjectAltName=DNS:us.example.com\nextendedKeyUsage=serverAuth\nbasicConstraints=CA:FALSE\n' >"$TLS/extensions"
"$REAL_OPENSSL" x509 -req -in "$TLS/leaf.csr" -CA "$TLS/ca.pem" -CAkey "$TLS/ca.key" -CAcreateserial -out "$TLS/leaf.pem" -days 20 -extfile "$TLS/extensions" >/dev/null 2>&1
cat "$TLS/leaf.pem" "$TLS/ca.pem" >"$TLS/fullchain.pem"
export SSL_CERT_FILE=$TLS/ca.pem
tests=(config bindings uninstall orphaned_install retry token_guide wizard panel_redirect prepare foreign dns install_stages phase_guard lock network backup_rollback backup_tamper backup_failure external_link upgrade_failure upgrade_success certificates doctor_readonly accept mutated_compose)
count=0; failed=0
for name in "${tests[@]}"; do
    mkdir "$SUITE/$name"
    if bash "$0" --case "$SUITE/$name" "test_$name" >"$SUITE/$name/output" 2>&1; then
        printf 'PASS %s\n' "$name"
    else
        printf 'FAIL %s\n' "$name"
        cat "$SUITE/$name/output"
        failed=$((failed+1))
    fi
    count=$((count+1))
done
printf '%s tests; %s failed\n' "$count" "$failed"
[[ $failed == 0 ]]
