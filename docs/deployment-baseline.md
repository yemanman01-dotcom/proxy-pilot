# 部署基线与阶段门槛

依据 v1.13（2026-12-19）提炼，可复用示例而非原始含节点信息的手册。

| 阶段 | 通过标准 |
| --- | --- |
| 1–3 SSH 与加固 | Mac/Windows 独立公钥可登录，保留恢复通道；验证后才禁止 root/密码登录及启用防火墙、Fail2ban、安全更新。 |
| 4 DNS | 核对 zone 与 DNS 记录，三个域名直指本机，80/TCP 可从公网访问；不擅自替换 NS。 |
| 5–6 Docker | 版本合格、镜像 digest 固定、Compose 校验、IPAM 与实际网络一致。旧网络缺 ip_range 或端点冲突先诊断，不把所有错误归因于端口。 |
| 7 Web TLS | 单独启动 Caddy，两个 HTTPS 域名证书校验通过且返回 503；已有服务不切回临时配置。 |
| 8 代理 TLS | acme.sh EC-384 HTTP-01（旧部署沿用 DNS-01），独立 staging；检查链、域名、有效期、密钥匹配，发布至只读挂载目录；systemd timer 续期。无 .live 不重启。 |
| 9 面板 | 启动 S-UI，验证回环 HTTP 后发布带独立 Caddy 认证的 HTTPS 入口；公网未认证返回 401。用户在浏览器完成初始化、改密及可信代理配置。 |
| 10–12 代理配置/投产 | 配置 TLS、VLESS TCP TLS 入站、独立客户端及订阅；验证实际代理流量和 8443 证书后才启用 .live 并验证钩子。首期安装自动化目标仅第 1–9 章。 |

## 证书与操作约定
- Caddy 数据在 /opt/s-ui/caddy/data（容器 /data/caddy/certificates），代理证书在 /opt/s-ui/cert/us（容器 /app/cert/us）。
- install-cert 先复制再执行钩子；失败后核对 staging，手动修复并复跑钩子后重新绑定 reloadcmd。
- 续期在 staging 校验后保留上一份有效证书；验收失败明确报错并保留旧版本，不无限重启。
- 新装代理只发布 8443/TCP，S-UI 和 Caddy 默认解析 latest 或指定标签后固定 digest。重跑与升级不自动跟随标签。
- 2096 不发布宿主机，反代用服务名，Trusted Proxies 只包含实际 Caddy 地址。
- 旧网络迁移属于显式维护操作，先检查端点和宿主机端口、备份、仅重建目标项目网络，核对 IPAM/pool 后分阶段启动。
- 升级需记录旧 digest、数据库及配置一致性备份，验收面板、订阅、实际代理及 TLS；数据库迁移时必须配套回滚。
- 现存服务不得以新装流程覆盖；当前实现及人工步骤边界见根目录 README；真实 VPS 验收尚未完成。
