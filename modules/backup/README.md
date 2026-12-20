# backup

暂停原活动续期任务与运行容器，配套备份数据库、配置、证书及 ACME 内容，校验 manifest 后恢复原活动状态；故障也尝试恢复原运行状态并报告恢复失败。Bash 实现：lib/maintenance.sh。

本地测试通过，真实 Docker/VPS 验收未完成。用法与限制见根目录 README。
