#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

uninstall_error() { printf 'STOP %s\n' "$*" >&2; exit 1; }
uninstall_command() {
    if ! timeout 90 "$@" >/dev/null 2>&1; then
        uninstall_error '卸载操作失败或超时，已保留现场。检查 Docker 和 systemd 后可重跑。'
    fi
}
uninstall_owned_directory() {
    [[ -d $1 && ! -L $1 && $(stat -c '%u:%a' "$1") == "$EUID:700" ]] ||
        uninstall_error '目录归属或权限不符，保留现场'
}
uninstall_check_layout() {
    if [[ -e $setup_dir || -L $setup_dir ]]; then
        uninstall_owned_directory "$setup_dir"
        local marker=$setup_dir/.proxypilot-bootstrap
        [[ -f $marker && ! -L $marker && $(cat "$marker") == proxypilot-bootstrap-v1 ]] ||
            uninstall_error '工具目录缺少 ProxyPilot 纳管标记'
        [[ ! -e $setup_dir/.bootstrap.lock && ! -L $setup_dir/.bootstrap.lock ]] ||
            uninstall_error '引导脚本持有或遗留锁，请先核对该过程是否仍在运行'
    fi
    if [[ -e $deploy_dir || -L $deploy_dir ]]; then
        uninstall_owned_directory "$deploy_dir"
        [[ -d $setup_dir ]] || uninstall_error '找不到向导工具目录，无法确认部署归属'
        local lock_file=$deploy_dir/.proxypilot.lock
        if [[ -e $lock_file || -L $lock_file ]]; then
            [[ -f $lock_file && ! -L $lock_file ]] || uninstall_error '部署锁路径异常'
            exec 9<"$lock_file"
            flock -n 9 || uninstall_error '还有安装、续期或维护任务在运行'
        fi
        local config=$deploy_dir/deployment.json plan=$setup_dir/plan.json mark=$deploy_dir/state/install.json
        if [[ -e $config || -L $config ]]; then
            [[ -f $config && ! -L $config && -f $plan && ! -L $plan ]] ||
                uninstall_error '无法确认部署配置归属'
            jq -es --arg root "$deploy_dir" '
                length==2 and (.[0]|del(.images))==(.[1]|del(.images)) and
                .[0].project=="proxypilot" and .[0].host.install_dir==$root
            ' "$config" "$plan" >/dev/null 2>&1 || uninstall_error '配置和安装规划不符，保留现场'
        else
            [[ -z $(find "$deploy_dir" -mindepth 1 -maxdepth 1 ! -name .proxypilot.lock -print -quit) ]] ||
                uninstall_error '部署目录缺少配置且已有文件，请先核实归属'
        fi
        if [[ -e $mark || -L $mark ]]; then
            if [[ ! -f $mark || -L $mark ]] ||
                ! jq -e '.owner=="proxypilot" and .project=="proxypilot"' "$mark" >/dev/null 2>&1; then
                uninstall_error '部署阶段记录归属不符'
            fi
        fi
    fi
}
uninstall_docker_resources() {
    if ! command -v docker >/dev/null; then
        [[ ! -f $deploy_dir/deployment.json ]] || uninstall_error 'Docker 命令缺失，无法确认部署容器状态'
        return 0
    fi
    local listing
    listing=$(timeout 30 docker ps --no-trunc -aq --filter label=com.docker.compose.project=proxypilot 2>/dev/null) ||
        uninstall_error '无法查询 Docker 容器'
    mapfile -t container_ids < <(printf '%s\n' "$listing" | sed '/^$/d')
    if (( ${#container_ids[@]} )); then
        timeout 30 docker inspect "${container_ids[@]}" 2>/dev/null |
            jq -e --arg dir "$deploy_dir" 'all(.[]; .Config.Labels as $l |
                $l["com.docker.compose.project.working_dir"]==$dir and
                $l["com.docker.compose.project.config_files"]==($dir+"/compose.yaml") and
                ($l["com.docker.compose.service"]=="caddy" or $l["com.docker.compose.service"]=="s-ui"))' >/dev/null ||
            uninstall_error '发现同名项目的其他容器，保留现场'
    fi
    listing=$(timeout 30 docker network ls --no-trunc --format '{{.ID}} {{.Name}}' 2>/dev/null) ||
        uninstall_error '无法查询 Docker 网络'
    network_id=$(awk '$2=="proxypilot_backend"{print $1}' <<<"$listing")
    if [[ -n $network_id ]]; then
        local ids_json
        ids_json=$(printf '%s\n' "${container_ids[@]}" | jq -Rn '[inputs | select(length>0)]')
        timeout 30 docker network inspect "$network_id" 2>/dev/null |
            jq -e --argjson ids "$ids_json" 'length==1 and (.[0] |
                .Labels["com.docker.compose.project"]=="proxypilot" and
                .Labels["com.docker.compose.network"]=="backend" and
                ((.Containers // {} | keys) - $ids | length)==0)' >/dev/null ||
            uninstall_error '目标 Docker 网络归属不符或含其他容器'
    fi
    if (( ${#container_ids[@]} )) || [[ -n $network_id ]]; then
        [[ -f $deploy_dir/deployment.json ]] || uninstall_error 'Docker 资源缺少对应部署配置'
    fi
}
uninstall_unit_files() {
    local timer=$units_dir/proxypilot-acme-renew.timer service=$units_dir/proxypilot-acme-renew.service exe
    if [[ -e $service || -L $service ]]; then
        [[ -f $service && ! -L $service && -f $deploy_dir/deployment.json ]] ||
            uninstall_error '续期 service 缺少对应部署记录'
        exe=$(jq -er '.acme.executable' "$deploy_dir/deployment.json")
        if ! grep -Fxq "ExecStart=$exe --home $deploy_dir/acme --cron" "$service" ||
            ! grep -Fxq 'Description=ProxyPilot ACME renewal' "$service"; then
            uninstall_error '续期 service 与此部署不符'
        fi
        unit_files+=("$service")
    fi
    if [[ -e $timer || -L $timer ]]; then
        if [[ ! -f $timer || -L $timer || ! -f $deploy_dir/deployment.json ]] ||
            ! grep -Fxq 'Description=ProxyPilot renewal timer' "$timer"; then
            uninstall_error '续期 timer 与此部署不符'
        fi
        unit_files+=("$timer")
    fi
}
uninstall_wizard() {
    local setup_dir=$1 deploy_dir=$2 units_dir=$3 archive_parent=$4 setup_lock=$5 answer archive network_id=''
    local -a container_ids=() unit_files=()
    exec 8>"$setup_lock"
    flock -n 8 || uninstall_error '还有安装或卸载任务在运行'
    uninstall_check_layout
    if [[ ! -e $setup_dir && ! -e $deploy_dir ]]; then
        printf '没有找到向导安装目录。\n'
        return
    fi
    uninstall_docker_resources
    uninstall_unit_files
    printf '将停止 ProxyPilot 服务、移除其容器及项目网络，并把数据和配置归档到 %s。\n' "$archive_parent"
    printf '输入 uninstall 确认，回车取消：'
    if ! IFS= read -r answer || [[ $answer != uninstall ]]; then
        printf '\n已取消。\n'
        return
    fi
    archive=$(mktemp -d "$archive_parent/proxypilot-archive.XXXXXX")
    printf '归档目录 %s\n' "$archive"
    if [[ -f $units_dir/proxypilot-acme-renew.timer ]]; then uninstall_command systemctl disable --now proxypilot-acme-renew.timer; fi
    if [[ -f $units_dir/proxypilot-acme-renew.service ]]; then uninstall_command systemctl stop proxypilot-acme-renew.service; fi
    if (( ${#container_ids[@]} )); then
        uninstall_command docker stop --time 30 "${container_ids[@]}"
        uninstall_command docker rm "${container_ids[@]}"
    fi
    if [[ -n $network_id ]]; then uninstall_command docker network rm "$network_id"; fi
    if (( ${#unit_files[@]} )); then
        mv -- "${unit_files[@]}" "$archive/"
        uninstall_command systemctl daemon-reload
    fi
    if [[ -d $deploy_dir ]]; then mv -- "$deploy_dir" "$archive/deployment"; fi
    if [[ -d $setup_dir ]]; then mv -- "$setup_dir" "$archive/setup"; fi
    printf 'PASS 卸载完成。可重新运行安装命令从头配置。\n'
}
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    [[ $# == 0 && -t 0 ]] || uninstall_error '请在交互终端运行 bash uninstall.sh'
    if (( EUID != 0 )); then exec sudo bash "$0"; fi
    uninstall_wizard /opt/proxypilot-setup /opt/s-ui /etc/systemd/system /opt /run/proxypilot-setup.lock
fi
