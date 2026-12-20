# rollback

先校验可信本地备份、旧镜像、网络和证书，保存现场后配套恢复数据库及旧 digest 并强制重建。重新核对历史凭据并验收。Bash 实现：lib/maintenance.sh。

本地测试通过，真实 Docker/VPS 验收未完成。用法与限制见根目录 README。
