#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
OUTPUT=${1:-$REPO/dist}
mkdir -p "$OUTPUT"
OUTPUT=$(cd "$OUTPUT" && pwd -P)
WORK=$(mktemp -d)
trap 'rm -rf -- "$WORK"' EXIT
mkdir "$WORK/proxy-pilot"
# Explicit allowlist: never package the working tree, credentials or deployment data.
files=(proxypilot install.sh uninstall.sh bootstrap.sh README.md config/deployment.example.yaml docs/bootstrap.md docs/manual-install.md
    lib/core.sh lib/install.sh lib/certificates.sh lib/verification.sh lib/maintenance.sh lib/check.sh lib/config.jq)
for file in "${files[@]}"; do
    [[ -f $REPO/$file && ! -L $REPO/$file ]] || { printf 'FAIL 安装包缺少预期源码\n' >&2; exit 1; }
    mkdir -p "$WORK/proxy-pilot/$(dirname "$file")"
    cp "$REPO/$file" "$WORK/proxy-pilot/$file"
done
chmod 700 "$WORK/proxy-pilot/proxypilot" "$WORK/proxy-pilot/bootstrap.sh"
COPYFILE_DISABLE=1 tar -czf "$OUTPUT/proxypilot.tar.gz.pending" -C "$WORK" proxy-pilot
mv "$OUTPUT/proxypilot.tar.gz.pending" "$OUTPUT/proxypilot.tar.gz"
(cd "$OUTPUT" && if command -v sha256sum >/dev/null; then sha256sum proxypilot.tar.gz; else shasum -a 256 proxypilot.tar.gz; fi) >"$OUTPUT/proxypilot.tar.gz.sha256"
printf 'PASS %s/proxypilot.tar.gz\nPASS %s/proxypilot.tar.gz.sha256\n' "$OUTPUT" "$OUTPUT"
# Single downloadable entry point. Verify the embedded archive before execution.
digest=$(cut -d' ' -f1 "$OUTPUT/proxypilot.tar.gz.sha256")
{
    cat <<'HEADER'
#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
[[ $EUID == 0 && -t 0 ]] || { echo '请使用交互终端和 sudo bash install.sh'; exit 1; }
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
base64 -d >"$work/package.tgz" <<'PAYLOAD'
HEADER
    base64 <"$OUTPUT/proxypilot.tar.gz"
    printf '\nPAYLOAD\n'
    printf 'digest=%s\n' "$digest"
    cat <<'FOOTER'
printf '%s  %s\n' "$digest" "$work/package.tgz" | sha256sum -c -
tar -xzf "$work/package.tgz" -C "$work" --no-same-owner
bash "$work/proxy-pilot/install.sh"
FOOTER
} >"$OUTPUT/install.sh.pending"
chmod 700 "$OUTPUT/install.sh.pending"
mv "$OUTPUT/install.sh.pending" "$OUTPUT/install.sh"
printf 'PASS %s/install.sh\n' "$OUTPUT"
