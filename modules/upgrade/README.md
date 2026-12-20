# upgrade

显式 digest 单组件升级；doctor → 拉取 → 一致性备份 → 修改 → 重建 → Web 探测。迁移失败不自动回滚；保留备份并等待重新 accept。Bash 实现：lib/maintenance.sh。

本地测试通过，真实 Docker/VPS 验收未完成。用法与限制见根目录 README。
