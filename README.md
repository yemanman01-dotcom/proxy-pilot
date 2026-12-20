# ProxyPilot

独立的个人网络代理服务部署与运维工具，面向 Ubuntu 24.04 LTS、Docker Compose、S-UI（sing-box）、Caddy、acme.sh 与 Cloudflare。与 AstraQuant 无运行、代码或仓库依赖。

**当前状态：项目初始化（未发布、不可用于生产安装）。** 本提交仅提供项目约束、架构、配置示例、模块接口规划与静态测试；安装、升级、回滚、诊断等命令尚未实现。基线为《DMIT VPS · S-UI 生产部署手册》v1.13（2026-12-19），采用证书前置与分阶段上线；实际版本与完整流程仍需测试。

## 目标架构

- Mac / Windows 通过独立 SSH 密钥管理 Ubuntu VPS。
- Caddy 独立管理 panel 与 sub 两个 HTTPS 域名（TCP 80/443）；管理入口双层认证，订阅不使用 Caddy Basic Auth。
- acme.sh 通过 Cloudflare DNS-01 单独签发代理域名证书（默认 EC-384），由 systemd timer 管理续期。
- S-UI 数据持久化；管理 2095 只绑定宿主机回环，2096 仅 Docker 内部，代理 TCP 8443。
- Compose 网络保留 Caddy 与 S-UI 静态地址，动态分配使用独立 IP 范围；镜像锁定 digest。
- 新装先完成三个域名的 TLS，再启动、初始化 S-UI，最后切换正式反代并进行实际代理验收。

## 规划中的命令

| 命令（尚未实现） | 用途 |
| --- | --- |
| proxypilot install | 手册第 1–9 章分阶段安装、接续及验收 |
| proxypilot doctor | 默认只读诊断，脱敏输出，不自动修复 |
| proxypilot backup | 一致性备份及校验 |
| proxypilot upgrade | 显式指定目标版本，备份、升级、验收 |
| proxypilot rollback | 使用指定备份恢复镜像与兼容数据库 |
| proxypilot status | 运行状态与续期检查 |

## 项目结构

- `config/`：部署参数和 Compose/Caddy 模板（示例，不直接上线）。
- `modules/`：安装、诊断、备份、升级、回滚模块设计。
- `docs/`：部署顺序及验收约定。
- `tests/`：初始化静态检查及后续测试计划。
- `AGENTS.md`：项目开发约束。

## 开发验证

本阶段无需安装 Docker 或访问真实 VPS，使用 Python 3 标准库运行：

```bash
python3 -m unittest discover -s tests -v
```

真实配置、证书、数据库、令牌和备份只存于目标主机或受保护的本地存储，不放入 Git。先阅读 `docs/deployment-baseline.md`。配置文件使用 example.com 与占位符，尚无渲染器，不要直接执行。
