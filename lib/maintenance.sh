#!/usr/bin/env bash
# Shared trap state is read by core.sh.
# shellcheck disable=SC2034
PAYLOAD=(db cert caddy acme compose.yaml deployment.json state)
system_state() {
    local output rc
    if output=$(timeout 60 systemctl is-active "$1" 2>/dev/null); then
        printf '%s\n' "$output"
    else
        rc=$?
        [[ $rc == 3 || $rc == 4 ]] || die '无法检查续期 unit 状态'
        printf '%s\n' "$output"
    fi
}
stop_unit() {
    local rc
    if timeout 60 systemctl stop "$1" >/dev/null 2>&1; then return; else rc=$?; fi
    [[ $rc == 5 ]] || die '无法暂停续期 unit'
}
quiesce() {
    RECREATE=$1; RESUME_ON_ERROR=$2; TIMER_ACTIVE=0
    local state services
    state=$(system_state "$PROJECT-acme-renew.timer")
    [[ $state != active ]] || TIMER_ACTIVE=1
    services=$(running)
    ORIGINAL_SERVICES=()
    while IFS= read -r service; do [[ -z $service ]] || ORIGINAL_SERVICES+=("$service"); done <<<"$services"
    QUIESCED=1
    stop_unit "$PROJECT-acme-renew.timer"
    state=$(system_state "$PROJECT-acme-renew.service")
    case "$state" in active|activating|deactivating) die '续期正在运行；等待结束后重试维护';; esac
    stop_unit "$PROJECT-acme-renew.service"
    if [[ -n $services ]]; then compose stop --timeout 30 "${ORIGINAL_SERVICES[@]}" >/dev/null; fi
}
resume_services() {
    local rc=0
    local -a flags=()
    [[ ${RECREATE:-0} == 0 ]] || flags=(--force-recreate)
    if [[ ${#ORIGINAL_SERVICES[@]} -gt 0 ]]; then
        timeout 180 docker compose --project-name "$PROJECT" --project-directory "$ROOT" -f "$ROOT/compose.yaml" \
            up -d --no-deps ${flags[@]+"${flags[@]}"} "${ORIGINAL_SERVICES[@]}" >/dev/null 2>&1 || rc=1
    fi
    if [[ $TIMER_ACTIVE == 1 ]]; then
        timeout 60 systemctl start "$PROJECT-acme-renew.timer" >/dev/null 2>&1 || rc=1
    fi
    QUIESCED=0
    return "$rc"
}
files_manifest() {
    local base=$1 path rel resolved target hash entries paths
    new_work
    entries=$(mktemp "$WORK/entries-XXXXXX"); paths=$(mktemp "$WORK/paths-XXXXXX")
    find "$base" -mindepth 1 -print0 >"$paths"
    while IFS= read -r -d '' path; do
        rel=${path#"$base/"}
        if [[ -L $path ]]; then
            resolved=$(realpath "$path")
            [[ $resolved == "$base/"* ]] || die '备份含越界或无效链接'
            target=$(readlink "$path")
            jq -nc --arg p "$rel" --arg t "$target" '{key:$p,value:{link:$t}}' >>"$entries"
        elif [[ -f $path ]]; then
            hash=$(sha256sum <"$path"); hash=${hash%% *}
            jq -nc --arg p "$rel" --arg h "$hash" '{key:$p,value:{sha256:$h}}' >>"$entries"
        else
            [[ -d $path ]] || die '备份不支持特殊设备或套接字'
        fi
    done <"$paths"
    jq -s 'from_entries' "$entries"
}
verify_backup() {
    new_work
    local path=$1 manifest actual expected content old
    [[ -d $path && ! -L $path && -d $path/payload && ! -L $path/payload ]] || die '备份必须是本地普通目录'
    manifest=$(json_file "$path/manifest.json")
    jq -e '.schema == 1 and .complete == true' <<<"$manifest" >/dev/null || die '备份未完成或版本不支持'
    actual=$(files_manifest "$path/payload" | jq -Sc .)
    expected=$(jq -eSc '.files' <<<"$manifest")
    [[ $actual == "$expected" ]] || die '备份校验失败；不修改现存部署'
    content=$(find "$path/payload" -mindepth 1 -maxdepth 1 -exec basename {} \; | sort)
    [[ $content == $'acme\ncaddy\ncert\ncompose.yaml\ndb\ndeployment.json\nstate' ]] || die '备份内容不完整'
    old=$(jq -e -f "$PILOT_HOME/lib/config.jq" "$path/payload/deployment.json" 2>/dev/null) || die '备份配置无效'
    [[ $(jq -Sc '.images' <<<"$old") == "$(jq -Sc '.images' <<<"$manifest")" ]] || die '备份镜像元数据不一致'
}
snapshot_stopped() {
    new_work
    BACKUP_ID=${1:-"$(date -u +%Y%m%dT%H%M%SZ)-$(run openssl rand -hex 4)"}
    local dest=$ROOT/backups/$BACKUP_ID entry files
    [[ ! -e $dest ]] || die '备份目标已存在'
    mkdir -p "$dest/payload"
    for entry in "${PAYLOAD[@]}"; do
        [[ -e $ROOT/$entry ]] || die '部署文件缺失；备份停止'
        cp -a -- "$ROOT/$entry" "$dest/payload/$entry"
    done
    files=$(files_manifest "$dest/payload")
    jq -n --arg project "$PROJECT" --argjson images "$(cfg '.images')" --argjson files "$files" \
        '{schema:1,complete:true,created:(now|floor),project:$project,images:$images,files:$files}' | atomic "$dest/manifest.json"
    verify_backup "$dest"
}
backup() {
    managed
    quiesce 0 1
    snapshot_stopped
    resume_services || die '备份已保留；恢复原容器或 timer 失败，请检查现场'
}
operation_mark() {
    jq -n --arg kind "$1" --arg status "$2" --arg backup "$BACKUP_ID" \
        '{kind:$kind,status:$status,backup:$backup}' | atomic "$ROOT/state/operation.json"
}
upgrade() {
    local component=$1 target=$2 previous
    managed
    image_ref "$target"
    previous=$(cfg ".images.$component")
    [[ $target != "$previous" ]] || die '目标镜像与当前相同'
    # Remove digest and an optional tag, preserving registry :port components.
    local old_repo=${previous%@*} new_repo=${target%@*}
    if [[ ${old_repo##*/} == *:* ]]; then old_repo=${old_repo%:*}; fi
    if [[ ${new_repo##*/} == *:* ]]; then new_repo=${new_repo%:*}; fi
    [[ $old_repo == "$new_repo" ]] || die '升级只能使用同一镜像仓库'
    doctor >/dev/null
    RUN_TIMEOUT=900 run docker pull "$target" >/dev/null
    quiesce 1 0
    snapshot_stopped
    invalidate
    operation_mark upgrade pending
    CONFIG=$(jq --arg c "$component" --arg t "$target" '.images[$c]=$t' <<<"$CONFIG")
    printf '%s\n' "$CONFIG" | atomic "$ROOT/deployment.json"
    render_compose | atomic "$ROOT/compose.yaml"
    compose config -q
    resume_services || die '升级启动失败；保留新状态与数据库备份，不自动回滚'
    require_running
    web_check
    operation_mark upgrade awaiting-acceptance
}
rollback() {
    local path=$1 old entry retained ref
    managed
    [[ ! -L $path ]] || die '备份目录不能是链接'
    path=$(realpath "$path")
    verify_backup "$path"
    old=$(json_file "$path/payload/deployment.json")
    jq -e --arg p "$PROJECT" '.project == $p' "$path/manifest.json" >/dev/null || die '备份属于其他项目'
    [[ $(jq -r '.host.install_dir' <<<"$old") == "$ROOT" ]] || die '备份属于其他部署'
    [[ $(jq -Sc '.network,.domains' <<<"$old") == "$(jq -Sc '.network,.domains' <<<"$CONFIG")" ]] || die '回滚不隐式迁移网络或域名'
    validate_pair "$path/payload/cert/current"
    for ref in "$(jq -r '.images.sui' <<<"$old")" "$(jq -r '.images.caddy' <<<"$old")"; do run docker image inspect "$ref" >/dev/null; done
    quiesce 1 0
    snapshot_stopped "before-rollback-$(run openssl rand -hex 6)"
    invalidate
    retained=$ROOT/backups/rollback-scene-$(run openssl rand -hex 6)
    mkdir "$retained"
    for entry in "${PAYLOAD[@]}"; do
        mv -- "$ROOT/$entry" "$retained/$entry"
        cp -a -- "$path/payload/$entry" "$ROOT/$entry"
    done
    CONFIG=$old
    invalidate
    compose config -q
    operation_mark rollback awaiting-acceptance
    resume_services || die '回滚启动失败；保留恢复数据及失败现场'
    require_running
    web_check
}
