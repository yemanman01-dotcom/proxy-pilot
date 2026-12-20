#!/usr/bin/env bash
# First-run setup: deliberately independent of jq and the deployment config.
set +x
set -Eeuo pipefail
umask 077

bootstrap_fail() { printf 'FAIL %s\n' "$*" >&3; exit 1; }
bootstrap_redact() {
    sed -E \
        -e 's/(Authorization:?[[:space:]]*Bearer[[:space:]]+)[^[:space:]]+/\1[REDACTED]/Ig' \
        -e 's/(password|passwd|token|secret)([=:][[:space:]]*)[^[:space:]]+/\1\2[REDACTED]/Ig' \
        -e 's/https?:\/\/[^/@[:space:]]+:[^/@[:space:]]+@/https:\/\/[REDACTED]@/g' \
        -e 's/[[:cntrl:]]/ /g' \
        | cut -c1-240
}
bootstrap_run() {
    local rc=0 detail=''
    "$@" >"$BOOT_WORK/command.stdout" 2>"$BOOT_WORK/command.stderr" || rc=$?
    if [[ $rc != 0 ]]; then
        detail=$(cat "$BOOT_WORK/command.stderr" "$BOOT_WORK/command.stdout" 2>/dev/null | tail -n 4 | bootstrap_redact)
        printf 'FAIL 前置命令失败（退出码 %s）：' "$rc" >&3
        if [[ -n $detail ]]; then printf '\n%s\n' "$detail" >&3; else printf '无可显示的错误摘要\n' >&3; fi
        printf '现场保留于 %s\n' "$BOOT_WORK" >&3
        exit "$rc"
    fi
}
bootstrap_os() {
    [[ -f /etc/os-release ]] || bootstrap_fail '仅支持 Ubuntu 24.04'
    if ! grep -Eq '^ID="?ubuntu"?$' /etc/os-release || ! grep -Eq '^VERSION_ID="?24\.04"?$' /etc/os-release; then bootstrap_fail '仅支持 Ubuntu 24.04'; fi
}
bootstrap_root() { [[ $EUID == 0 ]] || bootstrap_fail '首次引导需要 sudo/root'; }
bootstrap_path() {
    local path=$1 ancestor=$1
    [[ $path =~ ^/[A-Za-z0-9_./-]+$ && $path != */ && $path != *//* && $path != */./* && $path != */../* && $path != */. && $path != */.. ]] || bootstrap_fail 'prefix 必须是无空格的规范绝对路径'
    [[ $path == /*/* ]] || bootstrap_fail 'prefix 不能是系统根目录或一级目录'
    while [[ ! -e $ancestor && ! -L $ancestor ]]; do ancestor=${ancestor%/*}; [[ -n $ancestor ]] || ancestor=/; done
    [[ $(realpath "$ancestor") == "$ancestor" ]] || bootstrap_fail 'prefix 不能包含符号链接'
}
bootstrap_existing_docker() {
    local version
    version=$(docker version --format '{{.Server.Version}}' 2>/dev/null) || bootstrap_fail '已有 Docker 未正常工作；保留原部署，先排查服务'
    [[ ${version%%.*} =~ ^[0-9]+$ && ${version%%.*} -ge 28 ]] || bootstrap_fail '已有 Docker 低于 28；不自动升级既有服务'
    version=$(docker compose version --short 2>/dev/null) || bootstrap_fail '已有 Docker 缺少 Compose；不自动修改既有安装'
    version=${version#v}
    [[ ${version%%.*} =~ ^[0-9]+$ && ${version%%.*} -ge 2 ]] || bootstrap_fail '需要 Compose v2+'
}
bootstrap_packages() {
    export DEBIAN_FRONTEND=noninteractive
    bootstrap_run apt-get update
    bootstrap_run apt-get install -y --no-install-recommends --no-upgrade \
        ca-certificates curl jq dnsutils openssl util-linux coreutils iproute2 findutils tar gzip nano
}
bootstrap_has_docker() { command -v docker >/dev/null 2>&1; }
bootstrap_docker() {
    local etc=${1:-/etc}
    local docker_sources_dir=$etc/apt/sources.list.d
    local keyrings_dir=$etc/apt/keyrings
    if bootstrap_has_docker; then bootstrap_existing_docker; return; fi
    local package status arch candidate source key installed
    # Never remove conflicting packages or silently take over a partial install.
    for package in docker.io docker-compose docker-compose-v2 docker-doc docker-buildx podman-docker containerd runc docker-ce docker-ce-cli containerd.io; do
        status=$(dpkg-query -W -f='${Status}' "$package" 2>/dev/null || true)
        [[ $status != 'install ok installed' ]] || bootstrap_fail '发现既有或部分容器运行时；保持原样，先排查安装状态'
    done
    source=$docker_sources_dir/proxypilot-docker.sources
    key=$keyrings_dir/proxypilot-docker.asc
    arch=$(dpkg --print-architecture)
    case "$arch" in amd64|arm64) ;; *) bootstrap_fail '首次自动引导仅支持 amd64/arm64';; esac
    cat >"$BOOT_WORK/docker.sources" <<EOF
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: noble
Components: stable
Architectures: $arch
Signed-By: $key
EOF
    if [[ -e $source || -L $source ]]; then
        [[ ! -L $source && -f $source ]] || bootstrap_fail 'ProxyPilot Docker 软件源不是普通文件；不覆盖'
        if ! cmp -s "$source" "$BOOT_WORK/docker.sources"; then bootstrap_fail '已有不同的 ProxyPilot Docker 软件源；不覆盖'; fi
    fi
    # Do not introduce a duplicate source alongside another administrator's one.
    local other
    for other in "$etc/apt/sources.list" "$docker_sources_dir/"*.list "$docker_sources_dir/"*.sources; do
        [[ ! -f $other || $other == "$source" ]] && continue
        if [[ $other == "$docker_sources_dir/docker.sources" ]] && cmp -s "$other" "$BOOT_WORK/docker.sources"; then continue; fi
        if grep -q 'download.docker.com/linux/ubuntu' "$other"; then bootstrap_fail '已有其他 Docker 软件源；不自动改动'; fi
    done
    if [[ -e $key ]]; then
        [[ -f $key && ! -L $key ]] || bootstrap_fail 'Docker 软件源 keyring 不是普通文件；不覆盖'
        cp "$key" "$BOOT_WORK/docker.asc"
    else
        bootstrap_run curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
            --connect-timeout 15 --max-time 120 https://download.docker.com/linux/ubuntu/gpg -o "$BOOT_WORK/docker.asc"
    fi
    if [[ -e $key || -L $key ]]; then
        [[ ! -L $key && -f $key ]] || bootstrap_fail 'Docker 软件源 keyring 不是普通文件；不覆盖'
        if ! cmp -s "$key" "$BOOT_WORK/docker.asc"; then bootstrap_fail '已有不同的 Docker 软件源密钥；不覆盖'; fi
    fi
    bootstrap_run install -d -m 0755 "$keyrings_dir"
    bootstrap_run install -m 0644 "$BOOT_WORK/docker.asc" "$key"
    bootstrap_run install -m 0644 "$BOOT_WORK/docker.sources" "$source"
    bootstrap_run apt-get update
    local -a pinned=()
    for package in docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin; do
        # Read the entire version table to avoid SIGPIPE under pipefail.
        bootstrap_run env LC_ALL=C apt-cache policy "$package"
        candidate=$(awk '$1 == "Candidate:" && !seen++ {print $2}' "$BOOT_WORK/command.stdout")
        [[ -n $candidate && $candidate != '(none)' && $candidate =~ ^[A-Za-z0-9.+:~_-]+$ ]] || bootstrap_fail '官方软件源没有可安装的 Docker 版本'
        if [[ $package == docker-ce ]]; then
            local engine=${candidate#*:}; engine=${engine%%.*}
            [[ $engine =~ ^[0-9]+$ && $engine -ge 28 ]] || bootstrap_fail '软件源中的 Docker 低于 28'
        fi
        pinned+=("$package=$candidate")
    done
    # Resolve once, then give apt exact versions, and retain them for diagnosis.
    if [[ -e $PREFIX/docker-packages.pending ]]; then
        cmp -s "$PREFIX/docker-packages.pending" <(printf '%s\n' "${pinned[@]}") || bootstrap_fail '已有 Docker pending 版本记录不同；保留现场并先检查'
    else
        printf '%s\n' "${pinned[@]}" >"$PREFIX/docker-packages.pending"
    fi
    bootstrap_run apt-get install -y --no-install-recommends "${pinned[@]}"
    bootstrap_run systemctl enable --now docker
    bootstrap_existing_docker
    installed=$(dpkg-query -W -f='${Package}=${Version}\n' docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin)
    printf '%s\n' "$installed" >"$PREFIX/docker-packages.installed"
}
bootstrap_archive_check() {
    local archive=$1 expected=$2 entry
    tar -tzf "$archive" >"$BOOT_WORK/archive.entries" 2>/dev/null || bootstrap_fail 'ACME 下载包不可读取'
    while IFS= read -r entry; do
        [[ $entry == "$expected/"* && $entry != /* && $entry != */../* && $entry != */.. && $entry != *$'\r'* ]] || bootstrap_fail 'ACME 下载包路径无效'
    done <"$BOOT_WORK/archive.entries"
    [[ -s $BOOT_WORK/archive.entries ]] || bootstrap_fail 'ACME 下载包为空'
    tar -tvzf "$archive" >"$BOOT_WORK/archive.types" 2>/dev/null || bootstrap_fail 'ACME 下载包元数据无效'
    if grep -qv '^[-d]' "$BOOT_WORK/archive.types"; then bootstrap_fail 'ACME 下载包含链接或特殊文件'; fi
}
bootstrap_verify_acme() {
    local target=$1
    [[ -d $target && ! -L $target && -x $target/acme.sh && -f $target/dnsapi/dns_cf.sh && -f $target/.proxypilot-source.sha256 ]] || bootstrap_fail 'ACME 目标目录已存在且未纳管或不完整；不覆盖'
    # shellcheck disable=SC2016
    bootstrap_run bash -c 'cd "$1" && sha256sum -c .proxypilot-source.sha256' bash "$target"
}
bootstrap_acme() {
    local version=3.1.8 expected=acme.sh-3.1.8 hash
    local target=$PREFIX/tools/acme.sh/$version
    local archive=$BOOT_WORK/acme.tar.gz
    ACME_EXECUTABLE=$target/acme.sh
    if [[ -e $target || -L $target ]]; then
        bootstrap_verify_acme "$target"
        return
    fi
    bootstrap_run curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
        --connect-timeout 15 --max-time 180 "https://codeload.github.com/acmesh-official/acme.sh/tar.gz/refs/tags/$version" -o "$archive"
    bootstrap_archive_check "$archive" "$expected"
    bootstrap_run tar -xzf "$archive" -C "$BOOT_WORK" --no-same-owner
    [[ -f $BOOT_WORK/$expected/acme.sh && -f $BOOT_WORK/$expected/dnsapi/dns_cf.sh ]] || bootstrap_fail 'ACME 下载包缺少脚本或 Cloudflare 插件'
    grep -qx "VER=$version" "$BOOT_WORK/$expected/acme.sh" || bootstrap_fail 'ACME 下载包版本不符'
    hash=$(sha256sum <"$archive"); hash=${hash%% *}
    printf '%s\n' "$hash" >"$BOOT_WORK/$expected/.proxypilot-archive.sha256"
    # Store code only: no upstream install, profile changes, cron or certificate request.
    (cd "$BOOT_WORK/$expected" && find . -type f -exec sha256sum {} \;) >"$BOOT_WORK/source.sha256"
    mv "$BOOT_WORK/source.sha256" "$BOOT_WORK/$expected/.proxypilot-source.sha256"
    chmod 700 "$BOOT_WORK/$expected/acme.sh"
    mkdir -p "$PREFIX/tools/acme.sh"
    mv "$BOOT_WORK/$expected" "$target"
}
bootstrap_config() {
    local target=$PREFIX/deployment.json
    if [[ -e $target || -L $target ]]; then
        [[ -f $target && ! -L $target ]] || bootstrap_fail '配置路径不是普通文件；不覆盖'
        printf 'KEEP 已有配置保持原样\n'
        return
    fi
    jq --arg exe "$ACME_EXECUTABLE" '.acme.executable=$exe' "$BOOT_SOURCE/config/deployment.example.yaml" >"$BOOT_WORK/deployment.json"
    install -m 600 "$BOOT_WORK/deployment.json" "$target"
}
bootstrap_check() {
    local tool
    for tool in bash jq dig curl openssl flock timeout sha256sum realpath ip ss tar nano; do
        command -v "$tool" >/dev/null 2>&1 || bootstrap_fail "缺少前置工具：$tool"
    done
    bootstrap_existing_docker
    bootstrap_verify_acme "$PREFIX/tools/acme.sh/3.1.8"
    [[ -x $PREFIX/cli/proxypilot ]] || bootstrap_fail '固定运行入口未就绪；请重跑完整引导'
    bootstrap_run bash "$PREFIX/cli/proxypilot" --help
    printf 'PASS 首次引导依赖检查（不代表服务部署或代理验收）\n'
}
bootstrap_cleanup() {
    local code=$?
    trap - EXIT
    if [[ $code == 0 && -n ${BOOT_WORK:-} ]]; then rm -rf -- "$BOOT_WORK"; fi
    if [[ ${BOOT_OWNS_LOCK:-0} == 1 ]]; then rmdir "$PREFIX/.bootstrap.lock"; fi
    if [[ $code != 0 ]]; then printf 'STOP 首次引导未完成；保留已安装内容及 .bootstrap-* 现场，可重跑同一命令\n' >&3; fi
    exit "$code"
}
bootstrap_main() {
    exec 3>&2
    PREFIX=/opt/proxypilot
    local check=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --prefix) [[ $# -ge 2 ]] || bootstrap_fail '--prefix 缺少值'; PREFIX=$2; shift 2;;
            --check) check=1; shift;;
            --help|-h) printf '用法：sudo bash bootstrap.sh [--prefix /opt/proxypilot] [--check]\n'; return;;
            *) bootstrap_fail '未知选项';;
        esac
    done
    bootstrap_os
    bootstrap_path "$PREFIX"
    if [[ $check == 1 ]]; then bootstrap_check; return; fi
    bootstrap_root
    BOOT_SOURCE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
    [[ -f $BOOT_SOURCE/proxypilot && -f $BOOT_SOURCE/config/deployment.example.yaml && -f $BOOT_SOURCE/lib/core.sh ]] || bootstrap_fail '请先解压完整 ProxyPilot 安装包'
    # Check existing Docker before apt has any opportunity to change the host.
    if bootstrap_has_docker; then bootstrap_existing_docker; fi
    if [[ -e $PREFIX ]]; then
        [[ -d $PREFIX ]] || bootstrap_fail 'prefix 已存在且不是目录'
        if [[ -f $PREFIX/.proxypilot-bootstrap && ! -L $PREFIX/.proxypilot-bootstrap ]]; then
            [[ $(cat "$PREFIX/.proxypilot-bootstrap") == proxypilot-bootstrap-v1 ]] || bootstrap_fail 'prefix 纳管标记不符'
        else
            [[ -z $(find "$PREFIX" -mindepth 1 -maxdepth 1 -print -quit) ]] || bootstrap_fail 'prefix 已有未纳管内容；不覆盖'
        fi
    else
        mkdir -p "$PREFIX"
    fi
    # mkdir provides mutual exclusion even before util-linux/flock is installed.
    mkdir "$PREFIX/.bootstrap.lock" || bootstrap_fail '已有引导任务或残留引导锁；先确认原进程状态'
    BOOT_OWNS_LOCK=1
    trap bootstrap_cleanup EXIT
    chmod 700 "$PREFIX"
    printf 'proxypilot-bootstrap-v1\n' >"$PREFIX/.proxypilot-bootstrap"
    BOOT_WORK=$(mktemp -d "$PREFIX/.bootstrap-XXXXXX")
    printf 'STEP 1/4 安装基础工具\n'
    bootstrap_packages
    printf 'STEP 2/4 准备 Docker 与 Compose\n'
    bootstrap_docker /etc
    printf 'STEP 3/4 下载固定版本 acme.sh\n'
    bootstrap_acme
    printf 'STEP 4/4 准备固定运行入口和本机配置\n'
    bootstrap_cli
    bootstrap_config
    bootstrap_check
    if [[ ${PROXYPILOT_WIZARD:-0} == 1 ]]; then return 0; fi
    printf 'NEXT sudo nano %s/deployment.json\n' "$PREFIX"
    printf 'NEXT sudo %s/cli/proxypilot --config %s/deployment.json validate\n' "$PREFIX" "$PREFIX"
    printf 'NEXT sudo %s/cli/proxypilot --config %s/deployment.json install --phase prepare\n' "$PREFIX" "$PREFIX"
}

bootstrap_cli() {
    local target=$PREFIX/cli file
    local -a files=(proxypilot lib/core.sh lib/install.sh lib/certificates.sh lib/verification.sh lib/maintenance.sh lib/check.sh lib/config.jq)
    if [[ -e $target || -L $target ]]; then
        [[ -d $target && ! -L $target ]] || bootstrap_fail '固定运行入口路径已存在且不是普通目录'
        for file in "${files[@]}"; do
            if [[ -L $target/$file ]] || ! cmp -s "$BOOT_SOURCE/$file" "$target/$file"; then bootstrap_fail '已有不同的运行入口；不自动覆盖或升级'; fi
        done
        return
    fi
    mkdir -p "$BOOT_WORK/cli/lib"
    for file in "${files[@]}"; do
        [[ -f $BOOT_SOURCE/$file && ! -L $BOOT_SOURCE/$file ]] || bootstrap_fail '安装包缺少运行模块'
        cp "$BOOT_SOURCE/$file" "$BOOT_WORK/cli/$file"
    done
    chmod 700 "$BOOT_WORK/cli/proxypilot"
    mv "$BOOT_WORK/cli" "$target"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then bootstrap_main "$@" 2>/dev/null; fi
