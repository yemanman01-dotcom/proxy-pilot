# ProxyPilot

独立的 Ubuntu 24.04 / Docker Engine 28+ / Compose v2 代理运维工具，采用 **Bash 模块化脚本 + jq**，面向 S-UI、Caddy、acme.sh 与 Cloudflare。**VPS 可直接从公开 GitHub 安装包下载，无需安装 Git、配置 GitHub 凭据或安装 Python。**

当前工作区：**开发版，交互安装器尚未发布**。已实现首次引导、配置校验、分阶段安装、只读 doctor/status、一致性备份、指定 digest 升级、数据库配套回滚、证书续期发布和代理探测。自动测试及公开下载验证不代替真实 VPS 验收，当前尚未完成真实 Docker/VPS 端到端验收。

## 1. 准备 VPS 与域名

| 项目 | 要求 |
| --- | --- |
| 系统 | Ubuntu 24.04，amd64 或 arm64，有 root/sudo 权限 |
| 登录 | 已能 SSH 登录，保留供应商控制台/恢复通道 |
| 网络 | 可访问 GitHub 及下载域名、Ubuntu/Docker 软件源和镜像仓库 |
| 域名 | 自己管理的 Cloudflare zone，及 panel/sub/proxy 三个不同的子域名 |
| DNS | 三个子域名的全部 A/AAAA 直指 VPS，Cloudflare 设为 DNS only |
| 端口 | 保留实际 SSH 端口，放行 TCP 80、443、8443。面板只绑定回环，订阅端口不发布 |

SSH 密钥、恢复通道、供应商安全组、防火墙和面板初始化由操作者完成，脚本不修改 SSH 或主机防火墙。已有未纳管部署、端口或网络冲突会停止，不直接覆盖旧服务。

## 2. 安装前准备清单

- 确认 VPS 网卡直接持有公网 IPv4，三个不同的子域名各设一条 A 记录指向该地址。向导暂不支持只有 NAT 地址的主机。没有可用 IPv6 时不要添加 AAAA。
- 准备证书联系邮箱，确认能登录管理该域名的 Cloudflare 账户。安装时会提供授权链接，无需提前创建令牌或查找 Zone ID。
- 记录 SSH 端口并保留恢复通道。代理固定使用 8443/TCP，面板回环端口默认 2095，可选 1024–65535，不能与 SSH、8443 或 2096 冲突。
- S-UI 和 Caddy 初次安装默认选用 `latest`，分别回车即可。需要特定版本时输入对应仓库的标签。向导用 Buildx 查询摘要，查询失败时从 Docker Hub 核对。确认后按摘要部署，重跑、重启和升级不会自动追踪 `latest`。
- 准备两个独立账户的凭据，分别用于 S-UI 管理员和 Caddy 入口。另备一个可以建立 SSH 隧道的本地终端。

### 代理防火墙与入站规划

新装按下表在云安全组及主机适用的入站和转发策略中核对放行范围。向导不启用 UFW，不改 SSH 或云安全组。

| 用途 | 端口 | 访问范围 |
|---|---|---|
| SSH | 实际 SSH 端口/TCP | 保留管理来源及恢复入口 |
| Caddy | 80、443/TCP | 公网 |
| 代理 TLS | 8443/TCP | 公网 IPv4，容器和客户端均为 8443 |
| S-UI 管理与订阅 | 2095/TCP、2096/TCP | 默认管理仅回环，订阅仅容器网络 |

只发布一个代理入口。请在 S-UI 设置 TCP 8443 的 TLS 入站，客户端使用相同端口。没有额外 UDP 入口。旧版多端口部署需先迁移客户端并检查旧映射和安全组，向导遇到不兼容的旧规划会停止。

Docker 发布端口的流量可能绕过 UFW 的普通入站规则，参见 [Docker 防火墙说明](https://docs.docker.com/engine/network/packet-filtering-firewalls/)。请同时核对云安全组和 Docker 转发策略。

## 3. 一条命令开始安装

在 Ubuntu 24.04 的 SSH 交互终端粘贴下面一行。需要 Bash、curl、CA 证书、tar、gzip 和 sha256sum，普通用户需要 sudo。无需 Git、FTP、手动解包或填写版本号。

```bash
(f=$(mktemp) && trap 'rm -f -- "$f"' EXIT && curl -qfsSL --proto '=https' --proto-redir '=https' https://raw.githubusercontent.com/yemanman01-dotcom/proxy-pilot/main/setup.sh -o "$f" && bash "$f")
```

入口 `setup.sh` 会从 GitHub 下载安装器指定的固定提交 的完整源码，核对 SHA-256 后自动解包并调用 `install.sh`。请保留终端输入，勿使用 `curl | bash`。仅验证下载时，在上面命令的 `bash "$f"` 后追加 `--check`。如遇网络错误，检查能否访问 `raw.githubusercontent.com` 和 `codeload.github.com`。校验失败时请停止，不要跳过校验。

已有完整仓库的开发者可以在项目根目录直接运行 `sudo bash ./install.sh`。仓库中的 `install.sh` 依赖同目录模块，不能单独下载运行。旧版 Release 没有交互向导。

向导会先准备 Docker 和 acme.sh，再询问 IP、域名、邮箱、端口和镜像版本。确认规划后检查 DNS、端口与 Docker 网络，拉取镜像，启动 Caddy 并检查两个 HTTPS 入口的临时 503，签发代理证书，再启动 S-UI。不会修改 SSH 或主机防火墙。

### Cloudflare 授权，跟着终端做三步

向导停在“在此粘贴 Cloudflare 令牌”时，保持 SSH 窗口打开。已有仅限目标域名、具备以下两项权限的令牌可直接用。

1. 在自己的浏览器登录 Cloudflare，打开[预填权限的创建页面](https://dash.cloudflare.com/profile/api-tokens?permissionGroupKeys=%5B%7B%22key%22%3A%22dns%22%2C%22type%22%3A%22edit%22%7D%2C%7B%22key%22%3A%22zone%22%2C%22type%22%3A%22read%22%7D%5D&accountId=%2A&zoneId=all&name=ProxyPilot)。
2. **默认可能选中所有域名，请改成只授权自己的根域名。** 在“区域资源 / Zone Resources”选择“包括 / Include → 特定区域 / Specific zone → 向导显示的根域名”。权限只保留“区域 → DNS → 编辑”和“区域 → 区域 → 读取”。若跳回首页，请登录后重新打开链接。若未预填，选择“创建自定义令牌”并手动设置这两项。
3. 继续到摘要，确认只列出目标域名后创建令牌。复制令牌，在 SSH 窗口的隐藏提示处粘贴一次并回车。没有字符显示是正常的。请勿使用 Global API Key、复制整条测试命令或把令牌发给他人。

[Cloudflare 预填链接](https://developers.cloudflare.com/fundamentals/api/how-to/account-owned-token-template/)只填写表单，创建仍由本人确认。acme.sh 在服务器受限目录中保存续期凭据，撤销或过期会影响续期。留空回车可暂停，再次运行安装命令继续。签发尚未完成时可能需要重新粘贴。

## 4. 管理员初始化与发布

按向导打印的 SSH 命令在自己的电脑上建立隧道，替换 USER。通过回环地址访问面板。首次用户名可尝试 `admin`，初始凭据以所选 S-UI 版本为准。立即更改默认用户名和密码，重新登录，将 Trusted Proxies 仅设为向导显示的 Caddy 内部地址。代理入站与客户端统一使用 TCP 8443。使用 `/app/cert/current/fullchain.pem` 和 `/app/cert/current/key.pem`。

返回向导确认后再设置独立的 Caddy 账户。发布后先通过 Caddy 认证，再登录 S-UI。向导不自动创建 S-UI 用户或订阅，不展示管理员密码。继续执行第 6 节验收。

## 5. 中断与恢复

重跑第 3 节的命令。如果上次在 DNS、端口检查或拉取镜像时停止，部署目录还没有生成部署文件：

- 输入 `2` 从头填写。向导把旧规划和旧 CLI 保留在 `/opt/proxypilot-setup/previous-*`，复用 Docker 和已下载的工具。旧多端口规划也可这样重新填写。
- 规划兼容时可输入 `1` 继续。如果只修正了 DNS，等解析生效后直接继续。回车退出并保留现场。
- 报错中的 `domains.panel`、`domains.subscription`、`domains.proxy` 分别表示面板、订阅和代理域名。三个域名的 A 记录必须各自只指向填写的公网 IPv4，Cloudflare 设为 DNS only。

看到 `PASS 安装阶段：cert` 后若仍然退出，代理证书已签发。重跑会从面板阶段继续，无需准备第二份 Token。若面板仍未启动，请保留新的 `FAIL` 提示，安装器会标出失败环节。

向导使用 `/opt/proxypilot-setup` 保存工具、安装规划和 Caddy 凭据哈希，与旧版 `/opt/proxypilot` 分开。运行部署位于 `/opt/s-ui`。仅对配置一致的向导部署按已完成阶段继续，未纳管目录或配置冲突时停止。保留现场，勿删除数据库或证书。手工操作见[分阶段安装](docs/manual-install.md)。

## 6. 验收实际代理

在目标机准备连接此入站的独立客户端（例如单独运行的 sing-box 客户端），将其 SOCKS/HTTP 监听 URL、Caddy Basic 凭据和真实订阅 URL 写入权限 600 的 JSON 文件，字段分别为 `proxy`、`panel_basic`（`username:password`）、`subscription_url`。这些内容禁止入库。

```bash
sudo install -d -m 700 /opt/proxypilot/private
sudo nano /opt/proxypilot/private/acceptance.json
sudo chmod 600 /opt/proxypilot/private/acceptance.json
```

内容示例，均需替换为实际值：

```json
{
  "proxy": "socks5h://127.0.0.1:1080",
  "panel_basic": "operator:REPLACE_WITH_CADDY_PASSWORD",
  "subscription_url": "https://sub.example.com/sub/REPLACE_WITH_SUBSCRIPTION_PATH"
}
```

```bash
sudo /opt/s-ui/runtime/proxypilot --config /opt/s-ui/deployment.json accept --credentials-file /opt/proxypilot/private/acceptance.json
sudo /opt/s-ui/runtime/proxypilot --config /opt/s-ui/deployment.json doctor
```

accept 验证无凭据 401、有 Caddy 凭据 HTTP 200、订阅 HTTP 200、8443/TCP的实际证书及经指定客户端的 HTTPS 200 后才写 `.live`。代理探测禁用 NO_PROXY 绕过，并默认验证目标 TLS。操作者仍需核对独立客户端确实连接本部署入站、出口地址和 S-UI 登录；脚本不解析订阅语义，不把任意 HTTP 200 视为完整人工验收。

## 7. 日常维护

```bash
sudo /opt/s-ui/runtime/proxypilot --config /opt/s-ui/deployment.json doctor
sudo /opt/s-ui/runtime/proxypilot --config /opt/s-ui/deployment.json status
sudo /opt/s-ui/runtime/proxypilot --config /opt/s-ui/deployment.json backup
sudo /opt/s-ui/runtime/proxypilot --config /opt/s-ui/deployment.json upgrade --component sui --image 'alireza7/s-ui@sha256:REPLACE_WITH_VERIFIED_DIGEST'
sudo /opt/s-ui/runtime/proxypilot --config /opt/s-ui/deployment.json rollback --backup /opt/s-ui/backups/BACKUP_ID
```

backup 暂停原活动的续期 timer/service 和运行容器，复制数据库、证书、ACME、Caddy、配置和状态后校验，再恢复原容器及 timer 状态。备份含私钥、历史凭据和数据库，保存在目标机权限受限目录。manifest 校验用于发现损坏，不是来源认证，只恢复可信本地备份。

upgrade 先 doctor、拉取显式 digest、一致性备份，再修改一个组件并重建运行容器；请先阅读对应版本的迁移说明。失败保留新状态和备份，不自动回滚数据库。rollback 校验备份、部署归属、网络、证书有效性和旧镜像存在性后，保留失败现场并配套恢复全部数据库与旧 digest，强制重建挂载。回滚会恢复历史账号状态，重新开放前核对并再次撤销旧凭据。两者都撤销 `.live`，需要重新 accept；不删除旧镜像或历史备份。

续期在独立 staging 验证证书链、主机名、至少七天有效期和公私钥匹配，然后原子切换证书目录。没有 `.live` 时不重启 S-UI；已有 `.live` 时仅重启一次并校验实际证书。失败切回旧证书文件、撤销 `.live`、保留失败版本并停止，不循环重启；需要人工恢复服务及重新验收。

## 开发验证

运行 `bash scripts/package.sh` 生成 `dist/install.sh`，发布时将它和原有归档及校验文件一起上传。单文件内嵌归档及 SHA-256，执行前检查归档完整性，安装器本身依赖可信下载来源。

```bash
bash tests/test_shell.sh
bash tests/test_bootstrap.sh
shellcheck -x proxypilot bootstrap.sh lib/*.sh scripts/*.sh tests/*.sh tests/helpers/fake-tool tests/helpers/bootstrap-tool
```

测试使用真实文件系统、内核文件锁和本地 OpenSSL 证书；Docker/systemd/ACME/网络操作使用故障注入替身。测试也不依赖 Python；ShellCheck 仅用于开发。真实 VPS 的执行入口与验收记录见 [tests/README.md](tests/README.md)。独立 bootstrap 负责新机前置安装；正式 install 仍只检查依赖，不隐式安装软件。脚本不实现旧网络自动迁移或 SSH 加固。

运行入口为 `proxypilot`，功能模块位于 `lib/`：配置与公共操作、分阶段安装、证书、诊断验收、备份升级回滚分别维护。初始化保留的 Python 静态测试不计入 Bash 版本验收；生产运行和上述测试均不依赖 Python。已有旧部署的运行副本不会自动替换或接管。

实现接口依据 [S-UI Compose](https://github.com/alireza0/s-ui/blob/main/docker-compose.yml)、[acme.sh install-cert](https://github.com/acmesh-official/acme.sh#3-install-the-certificate-to-apachenginx)、[Caddy reload](https://caddyserver.com/docs/command-line#caddy-reload)；配置模板仅供查看，以渲染器输出为准。
