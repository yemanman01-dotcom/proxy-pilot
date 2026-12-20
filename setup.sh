#!/usr/bin/env bash
# Standalone public downloader. Keep this revision and archive digest paired.
set -Eeuo pipefail
umask 077
revision=9ce799c695d483fd560d401074b3dad366286e14
archive_sha256=a380bcdfe4abd055c0bc4ab1ee2654160a6bf013467fd5a6ae64562873868d67
case "$*" in
    --check) ;;
    '') [[ -t 0 ]] || { echo '请在 SSH 交互终端运行，不要将 curl 输出直接管道给 bash。' >&2; exit 1; } ;;
    *) echo '用法：bash setup.sh [--check]' >&2; exit 2 ;;
esac
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
echo '正在下载 ProxyPilot 安装文件…'
curl -qfsSL --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 180 --retry 2 \
    "https://codeload.github.com/yemanman01-dotcom/proxy-pilot/tar.gz/$revision" -o "$work/source.tar.gz"
(cd "$work" && printf '%s  source.tar.gz\n' "$archive_sha256" | sha256sum -c -)
tar -xzf "$work/source.tar.gz" -C "$work" --no-same-owner
src=$work/proxy-pilot-$revision
for file in install.sh uninstall.sh bootstrap.sh proxypilot lib/{core,install,verification,maintenance,certificates,check}.sh lib/config.jq config/deployment.example.yaml; do
    [[ -s $src/$file && ! -L $src/$file ]] || { echo "安装文件缺失：$file" >&2; exit 1; }
    case "$file" in *.sh|proxypilot) bash -n "$src/$file" ;; esac
done
echo "PASS 下载、校验、解包及入口检查（${revision:0:7}）"
if [[ ${1:-} == --check ]]; then exit 0; fi
cd "$src"
if (( EUID == 0 )); then bash ./install.sh; else sudo bash ./install.sh; fi
