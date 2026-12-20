# ProxyPilot

独立的 Ubuntu 24.04 / Docker Engine 28+ / Compose v2 代理运维工具，采用 **Bash 模块化脚本 + jq**，面向 S-UI、Caddy、acme.sh 与 Cloudflare。**VPS 可直接从公开 GitHub 安装包下载，无需安装 Git、配置 GitHub 凭据或安装 Python。**

当前工作区：**开发版，交互安装器尚未发布**。已实现首次引导、配置校验、分阶段安装、只读 doctor/status、一致性备份、指定 digest 升级、数据库配套回滚、证书续期发布和代理探测。自动测试及公开下载验证不代替真实 VPS 验收，当前尚未完成真实 Docker/VPS 端到端验收。

## 1. 准备 VPS 与域名

| 项目 | 要求 |
| --- | --- |
| 系统 | Ubuntu 24.04，amd64 或 arm64，有 root/sudo 权限 |
| 登录 | 已能 SSH 登录，保留供应商控制台/恢复通道 |
| 网络 | 可访问 GitHub 及下载域名、Ubuntu/Docker 软件源和镜像仓库 |
| 域名 | 自己管理的 DNS 域名，及 panel/sub/proxy 三个不同的子域名 |
| DNS | 三个子域名的全部 A/AAAA 直指 VPS，Cloudflare 设为 DNS only |
| 端口 | 保留实际 SSH 端口，放行 TCP 80、443、8443。面板只绑定回环，订阅端口不发布 |

SSH 密钥、恢复通道、供应商安全组、防火墙和面板初始化由操作者完成，脚本不修改 SSH 或主机防火墙。已有未纳管部署、端口或网络冲突会停止，不直接覆盖旧服务。

## 2. 安装前准备清单

- 确认 VPS 网卡直接持有公网 IPv4，三个不同的子域名各设一条 A 记录指向该地址。向导暂不支持只有 NAT 地址的主机。没有可用 IPv6 时不要添加 AAAA。
- 准备证书联系邮箱。新安装通过 TCP 80 自动验证代理域名，首次签发和续期均无需 Cloudflare Token。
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

### 自动签发代理证书

新安装会用 acme.sh 通过 Caddy 的 80/TCP HTTP-01 路径自动完成签发和续期。代理证书由 acme.sh 独立管理。确保代理域名直指 VPS，且公网能访问 80/TCP。使用 Cloudflare 的域名设为 DNS only（灰云）。[Let’s Encrypt HTTP-01 说明](https://letsencrypt.org/docs/challenge-types/#http-01-challenge)

已有部署保留原来的证书和续期方式。若旧版只保存了规划、尚未生成部署文件，可在重跑时选 `2` 重新规划，以使用 HTTP-01。

## 4. 在浏览器完成 S-UI 初始化

安装最后一步设置独立的 Caddy 账号。安装器确认公网 HTTPS 入口要求 Caddy 认证后，会打印 S-UI 登录链接。在自己电脑的浏览器打开链接：

1. 用刚设置的 Caddy 账号通过浏览器认证。使用独立的强密码保护这个入口。
2. 登录 S-UI。初始管理员凭据以所选版本为准。立即更改 `admin` 密码，再用新密码重新登录。
3. 将 Trusted Proxies 设为向导打印的 Caddy 内部地址。代理入站及客户端统一使用 TCP 8443。代理入站的证书路径为 `/app/cert/current/fullchain.pem`，私钥路径为 `/app/cert/current/key.pem`。

浏览器操作完成后执行第 6 节的实际代理验收。安装过程无需配置 SSH 隧道，也不会代填管理员密码或替你确认已经改密。

## 5. 中断与恢复

重跑第 3 节的命令。如果上次在 DNS、端口检查或拉取镜像时停止，部署目录还没有生成部署文件：

- 输入 `2` 从头填写。向导把旧规划和旧 CLI 保留在 `/opt/proxypilot-setup/previous-*`，复用 Docker 和已下载的工具。旧多端口规划也可这样重新填写。
- 规划兼容时可输入 `1` 继续。如果只修正了 DNS，等解析生效后直接继续。回车退出并保留现场。
- 报错中的 `domains.panel`、`domains.subscription`、`domains.proxy` 分别表示面板、订阅和代理域名。三个域名的 A 记录必须各自只指向填写的公网 IPv4，Cloudflare 设为 DNS only。

看到 `PASS 安装阶段：cert` 后若仍然退出，代理证书已签发。重跑会从面板阶段继续，无需准备第二份 Token。若面板仍未启动，请保留新的 `FAIL` 提示，安装器会标出失败环节。

向导使用 `/opt/proxypilot-setup` 保存工具、安装规划和 Caddy 凭据哈希，与旧版 `/opt/proxypilot` 分开。运行部署位于 `/opt/s-ui`。仅对配置一致的向导部署按已完成阶段继续，未纳管目录或配置冲突时停止。保留现场，勿删除数据库或证书。手工操作见[分阶段安装](docs/manual-install.md)。

### 卸载并从头安装

在 VPS 的交互式 SSH 终端执行下方命令，并输入 `uninstall` 确认。脚本只处理默认向导创建的部署。

```bash
(f=$(mktemp) && trap 'rm -f -- "$f"' EXIT && curl -qfsSL --proto '=https' --proto-redir '=https' https://raw.githubusercontent.com/yemanman01-dotcom/proxy-pilot/main/uninstall.sh -o "$f" && bash "$f")
```

它会停止 ProxyPilot 的续期任务，移除项目容器和网络，并将工具、部署配置、数据库、证书和凭据移到仅 root 可读的 `/opt/proxypilot-archive.*`。保留 Docker、镜像、SSH 和主机防火墙。看到卸载成功后，重跑第 3 节的安装命令即可从 DNS 和镜像选择开始。重复申请公网证书可能触发 Let’s Encrypt 签发限额。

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

accept 验证无凭据 401、有 Caddy 凭据时面板或同站登录页返回 HTTP 200、订阅返回 HTTP 200、8443/TCP 的实际证书及经指定客户端的 HTTPS 200 后才写 `.live`。代理探测禁用 NO_PROXY 绕过，并默认验证目标 TLS。操作者仍需核对独立客户端确实连接本部署入站、出口地址和 S-UI 登录；脚本不解析订阅语义，不把任意 HTTP 200 视为完整人工验收。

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
