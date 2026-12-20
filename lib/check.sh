#!/usr/bin/env bash
set +x
set -Eeuo pipefail
umask 077
PILOT_HOME=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
# shellcheck source=lib/core.sh
source "$PILOT_HOME/lib/core.sh"
load_config "$1"
shift
case "${1:-}" in
    preflight|managed|network_existing|dns_check|compose_check|require_running|verify_images|cert_check|web_check|proxy_tls|timer_check|port_bindings|acceptance_check) "$@";;
    *) die '未知检查';;
esac
