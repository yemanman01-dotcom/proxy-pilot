#!/usr/bin/env bash
# Function replacements are invoked by the sourced bootstrap implementation.
# shellcheck disable=SC2329,SC2317,SC2016
set -Eeuo pipefail
umask 077
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
export REPO
fail() { printf 'ASSERT %s\n' "$*" >&2; exit 1; }
expect_fail() { if ( "$@" ) >"$CASE/error" 2>&1; then fail 'expected failure'; fi; }
fixture() {
    mkdir -p "$CASE/bin" "$CASE/source/acme.sh-3.1.8/dnsapi" "$CASE/etc/apt/sources.list.d" "$CASE/work" "$CASE/prefix"
    printf '#!/bin/sh\nVER=3.1.8\nprintf "v3.1.8\\n"\n' >"$CASE/source/acme.sh-3.1.8/acme.sh"
    printf '# test DNS hook\n' >"$CASE/source/acme.sh-3.1.8/dnsapi/dns_cf.sh"
    COPYFILE_DISABLE=1 tar -czf "$CASE/acme.tar.gz" -C "$CASE/source" acme.sh-3.1.8
    : >"$CASE/calls"
    local tool
    for tool in docker apt-get apt-cache dpkg-query dpkg curl systemctl nano dig ip ss; do
        ln -s "$REPO/tests/helpers/bootstrap-tool" "$CASE/bin/$tool"
    done
    if ! command -v flock >/dev/null; then ln -s "$REPO/tests/helpers/flock.pl" "$CASE/bin/flock"; fi
    export PATH="$CASE/bin:$PATH"
}
load_bootstrap() {
    # shellcheck source=bootstrap.sh
    source "$REPO/bootstrap.sh"
    exec 3>&2
    PREFIX=$CASE/prefix; BOOT_WORK=$CASE/work; BOOT_SOURCE=$REPO
}
test_package() {
    bash "$REPO/scripts/package.sh" "$CASE/package"
    bash -n "$CASE/package/install.sh"
    sed -n "/^base64 -d /,/^PAYLOAD$/p" "$CASE/package/install.sh" | sed '1d;$d' | base64 -d >"$CASE/archive"
    cmp "$CASE/archive" "$CASE/package/proxypilot.tar.gz"
    (cd "$CASE/package" && sha256sum -c proxypilot.tar.gz.sha256)
    tar -tzf "$CASE/package/proxypilot.tar.gz" >"$CASE/entries"
    grep -qx proxy-pilot/install.sh "$CASE/entries"
    grep -qx proxy-pilot/uninstall.sh "$CASE/entries"
    grep -qx proxy-pilot/bootstrap.sh "$CASE/entries"
    grep -qx proxy-pilot/lib/core.sh "$CASE/entries"
    if grep -Eq '(\.py$|/db/|/backups/|/secrets/|/tests/|/deployment.json$)' "$CASE/entries"; then fail 'unexpected packaged content'; fi
    mkdir "$CASE/unpacked"
    tar -xzf "$CASE/package/proxypilot.tar.gz" -C "$CASE/unpacked"
    bash "$CASE/unpacked/proxy-pilot/proxypilot" --config "$CASE/unpacked/proxy-pilot/config/deployment.example.yaml" validate
}
test_acme() {
    load_bootstrap
    bootstrap_acme
    [[ -x $ACME_EXECUTABLE ]] || fail 'ACME executable missing'
    bootstrap_acme
    [[ $(grep -c '^curl ' "$CASE/calls") == 1 ]] || fail 'ACME unnecessarily downloaded twice'
    printf tamper >>"$ACME_EXECUTABLE"
    expect_fail bootstrap_acme
}
test_bad_archive() {
    load_bootstrap
    ln -s /etc/passwd "$CASE/source/acme.sh-3.1.8/leak"
    COPYFILE_DISABLE=1 tar -czf "$CASE/acme.tar.gz" -C "$CASE/source" acme.sh-3.1.8
    expect_fail bootstrap_acme
    [[ ! -e $PREFIX/tools ]] || fail 'unsafe archive extracted'
}
test_download_failure() {
    load_bootstrap
    touch "$CASE/fail-download"
    expect_fail bootstrap_acme
    [[ ! -e $PREFIX/tools ]] || fail 'failed download continued'
}
test_redacted_diagnostic() {
    load_bootstrap
    touch "$CASE/fail-apt"
    if bash -c 'source "$REPO/bootstrap.sh"; exec 3>&2; BOOT_WORK="$CASE/work"; bootstrap_run apt-get update' 2>"$CASE/error"; then fail 'expected apt failure'; fi
    grep -q 'simulated repository metadata failure' "$CASE/error" || fail 'safe apt diagnostic missing'
    grep -q "$BOOT_WORK" "$CASE/error" || fail 'failure scene path missing'
    if printf 'password=hunter2 https://user:secret@example.test/repo\n' | bootstrap_redact | grep -Eq 'hunter2|user:secret'; then fail 'diagnostic secret leaked'; fi
}
test_docker_fresh() {
    load_bootstrap
    bootstrap_has_docker() { return 1; }
    bootstrap_docker "$CASE/etc"
    grep -q 'docker-ce=5:29.0.0-1~ubuntu.24.04~noble' "$CASE/calls" || fail 'unversioned Docker installation'
    [[ -f $PREFIX/docker-packages.installed ]] || fail 'installation versions not recorded'
    grep -q 'systemctl enable --now docker' "$CASE/calls"
}
test_policy_failure() {
    load_bootstrap
    bootstrap_has_docker() { return 1; }
    touch "$CASE/fail-policy"
    if (bootstrap_docker "$CASE/etc") >"$CASE/error" 2>&1; then fail 'policy failure ignored'; fi
    [[ ! -e $PREFIX/docker-packages.pending ]] || fail 'recorded incomplete versions'
    ! grep -q 'apt-get install' "$CASE/calls" || fail 'installation after failed query'
}
test_docker_retry_own_source() {
    load_bootstrap
    bootstrap_has_docker() { return 1; }
    touch "$CASE/fail-apt"
    if (bootstrap_docker "$CASE/etc") 2>"$CASE/first-error"; then fail 'expected first apt failure'; fi
    [[ -f $CASE/etc/apt/sources.list.d/proxypilot-docker.sources && -f $CASE/etc/apt/keyrings/proxypilot-docker.asc ]] || fail 'expected retry scene missing'
    rm "$CASE/fail-apt"
    bootstrap_docker "$CASE/etc"
    grep -q 'docker-ce=5:29.0.0-1~ubuntu.24.04~noble' "$CASE/calls" || fail 'retry did not install pinned Docker'
}
test_docker_existing() {
    load_bootstrap
    bootstrap_docker "$CASE/etc"
    ! grep -q 'apt-get\|curl' "$CASE/calls" || fail 'existing Docker changed'
    export FAKE_ENGINE=27.0.0
    expect_fail bootstrap_docker "$CASE/etc"
    ! grep -q 'apt-get\|curl' "$CASE/calls" || fail 'old Docker automatically upgraded'
}
test_conflict() {
    load_bootstrap
    bootstrap_has_docker() { return 1; }
    touch "$CASE/conflict-package"
    expect_fail bootstrap_docker "$CASE/etc"
    ! grep -q 'apt-get\|curl' "$CASE/calls" || fail 'conflicting runtime changed'
}
test_config_preserved() {
    load_bootstrap
    ACME_EXECUTABLE=$PREFIX/tools/acme.sh/3.1.8/acme.sh
    bootstrap_config
    jq -e --arg exe "$ACME_EXECUTABLE" '.acme.executable == $exe' "$PREFIX/deployment.json" >/dev/null
    printf 'original settings' >"$PREFIX/deployment.json"
    bootstrap_config
    [[ $(cat "$PREFIX/deployment.json") == 'original settings' ]] || fail 'existing config overwritten'
}
test_cli_preserved() {
    load_bootstrap
    bootstrap_cli
    bootstrap_cli
    [[ -x $PREFIX/cli/proxypilot ]] || fail 'fixed CLI missing'
    bash "$PREFIX/cli/proxypilot" --config "$REPO/config/deployment.example.yaml" validate
    printf '\n# retained local edit\n' >>"$PREFIX/cli/lib/core.sh"
    expect_fail bootstrap_cli
    grep -q 'retained local edit' "$PREFIX/cli/lib/core.sh" || fail 'existing CLI overwritten'
}
test_main() {
    load_bootstrap
    bootstrap_os() { :; }; bootstrap_root() { :; }
    (bootstrap_main --prefix "$CASE/prefix")
    [[ ! -d $PREFIX/.bootstrap.lock ]] || fail 'lock not released'
}
test_main_failure() {
    load_bootstrap
    bootstrap_os() { :; }; bootstrap_root() { :; }
    touch "$CASE/fail-download"
    # Main installs its EXIT trap; keep the failure in its own process.
    expect_fail bash -Eeuo pipefail -c 'source "$REPO/bootstrap.sh"; bootstrap_os() { :; }; bootstrap_root() { :; }; bootstrap_main --prefix "$CASE/prefix"'
    [[ ! -e $CASE/prefix/deployment.json ]] || fail 'configuration created after failure'
    [[ -n $(find "$CASE/prefix" -name '.bootstrap-*' -type d) ]] || fail 'failure scene removed'
    [[ ! -d $CASE/prefix/.bootstrap.lock ]] || fail 'failure lock not released'
}
if [[ ${1:-} == --case ]]; then CASE=$2; export CASE; fixture; "$3"; exit; fi
SUITE=$(mktemp -d); SUITE=$(cd "$SUITE" && pwd -P)
trap 'rm -rf -- "$SUITE"' EXIT
failed=0; count=0
for name in package acme bad_archive download_failure redacted_diagnostic docker_fresh policy_failure docker_retry_own_source docker_existing conflict config_preserved cli_preserved main main_failure; do
    mkdir "$SUITE/$name"
    if bash "$0" --case "$SUITE/$name" "test_$name" >"$SUITE/$name/output" 2>&1; then printf 'PASS %s\n' "$name"
    else printf 'FAIL %s\n' "$name"; cat "$SUITE/$name/output"; failed=$((failed+1)); fi
    count=$((count+1))
done
printf '%s bootstrap tests; %s failed\n' "$count" "$failed"
[[ $failed == 0 ]]
