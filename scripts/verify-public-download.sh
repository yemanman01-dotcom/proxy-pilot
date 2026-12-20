#!/usr/bin/env bash
# Read-only publication check. Does not run bootstrap or install host packages.
set -Eeuo pipefail
umask 077
VERSION=${1:-v0.1.1-dev.1}
[[ $VERSION =~ ^v[0-9][A-Za-z0-9.-]*$ ]] || { printf 'FAIL 无效版本\n' >&2; exit 1; }
WORK=$(mktemp -d)
trap 'rm -rf -- "$WORK"' EXIT
BASE=https://github.com/yemanman01-dotcom/proxy-pilot/releases/download/$VERSION
for name in proxypilot.tar.gz proxypilot.tar.gz.sha256; do
    # -q disables user curlrc; no Authorization, cookies, netrc or GitHub credentials.
    curl -q --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
        --connect-timeout 15 --max-time 180 "$BASE/$name" -o "$WORK/$name"
done
(cd "$WORK" && sha256sum -c proxypilot.tar.gz.sha256)
tar -tzf "$WORK/proxypilot.tar.gz" >"$WORK/files"
while IFS= read -r entry; do
    [[ $entry == proxy-pilot/* && $entry != */../* && $entry != */.. ]] || { printf 'FAIL 安装包路径无效\n' >&2; exit 1; }
done <"$WORK/files"
tar -xzf "$WORK/proxypilot.tar.gz" -C "$WORK" --no-same-owner
for file in bootstrap.sh proxypilot lib/core.sh lib/install.sh lib/certificates.sh lib/maintenance.sh lib/verification.sh lib/check.sh lib/config.jq config/deployment.example.yaml README.md docs/bootstrap.md; do
    [[ -f $WORK/proxy-pilot/$file ]] || { printf 'FAIL 安装包不完整\n' >&2; exit 1; }
done
bash "$WORK/proxy-pilot/proxypilot" --config "$WORK/proxy-pilot/config/deployment.example.yaml" validate
grep -q "$VERSION" "$WORK/proxy-pilot/README.md"
printf 'PASS %s 匿名下载、摘要、完整性及 Bash 配置入口；尚未执行 VPS 部署\n' "$VERSION"
