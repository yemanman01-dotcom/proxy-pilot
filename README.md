# ProxyPilot

独立的 Ubuntu 24.04 / Docker Engine 28+ / Compose v2 代理运维工具，采用 **Bash 模块化脚本 + jq**，面向 S-UI、Caddy、acme.sh 与 Cloudflare。**VPS 可直接从公开 GitHub 安装包下载，无需安装 Git、配置 GitHub 凭据或安装 Python。**

当前版本：**v0.1.1-dev.1，开发预发布版**。已实现首次引导、配置校验、分阶段安装、只读 doctor/status、一致性备份、指定 digest 升级、数据库配套回滚、证书续期发布和代理探测。自动测试及公开下载验证不代替真实 VPS 验收，当前尚未完成真实 Docker/VPS 端到端验收。

## 1. 准备 VPS 与域名

| 项目 | 要求 |
| --- | --- |
| 系统 | Ubuntu 24.04，amd64 或 arm64，有 root/sudo 权限 |
| 登录 | 已能 SSH 登录，保留供应商控制台/恢复通道 |
| 网络 | 可访问 GitHub 及下载域名、Ubuntu/Docker 软件源和镜像仓库 |
| 域名 | 自己管理的 Cloudflare zone，及 panel/sub/proxy 三个不同的子域名 |
| DNS | 三个子域名的全部 A/AAAA 直指 VPS，Cloudflare 设为 DNS only |
| 端口 | 保留实际 SSH 端口；准备 TCP 80、443、8443；2095 不对公网开放，2096 不发布 |

SSH 密钥、恢复通道、供应商安全组、防火墙和面板初始化由操作者完成，脚本不修改 SSH 或主机防火墙。已有未纳管部署、端口或网络冲突会停止，不直接覆盖旧服务。

## 2. 在 VPS 下载并执行首次引导

先 SSH 登录 VPS，在其终端完整执行以下两个代码块。root 用户可省略 `sudo`。

```bash
sudo apt-get update && sudo apt-get install -y ca-certificates curl tar gzip
```

```bash
bash <<'PILOT_DOWNLOAD'
set -euo pipefail
pilot_version=v0.1.1-dev.1
pilot_source_dir=$(mktemp -d "$HOME/proxy-pilot.XXXXXX")
pilot_release_url="https://github.com/yemanman01-dotcom/proxy-pilot/releases/download/$pilot_version"

curl --fail --location --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 180 \
  "$pilot_release_url/proxypilot.tar.gz" -o "$pilot_source_dir/proxypilot.tar.gz"
curl --fail --location --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 60 \
  "$pilot_release_url/proxypilot.tar.gz.sha256" -o "$pilot_source_dir/proxypilot.tar.gz.sha256"
(cd "$pilot_source_dir" && sha256sum -c proxypilot.tar.gz.sha256)
tar -xzf "$pilot_source_dir/proxypilot.tar.gz" -C "$pilot_source_dir" --no-same-owner
sudo bash "$pilot_source_dir/proxy-pilot/bootstrap.sh"
PILOT_DOWNLOAD
```

完成信号：先出现 `proxypilot.tar.gz: OK`，最后出现 `PASS 首次引导依赖检查`。下载、校验或引导失败，后续步骤停止。

引导准备基础工具、Docker/Compose、固定版本 acme.sh，并生成权限 600 的 `/opt/proxypilot/deployment.json`。固定命令入口为 `/opt/proxypilot/cli/proxypilot`；已有兼容的 Docker 会复用，已有配置和不同版本的入口不自动覆盖。此时尚未申请证书或启动代理服务。重跑、源码下载和 SCP 备用路径见 [首次引导说明](docs/bootstrap.md)。

## 3. 填写配置并准备部署

```bash
sudo nano /opt/proxypilot/deployment.json
```

配置采用 **JSON 语法（合法 YAML 子集）**，由 jq 解析，不作为 Shell 代码执行。示例文件名虽然是 `.yaml`，也不能改成普通 YAML。填写以下项目，真实值只保存在 VPS，不写回源码或仓库：

| 字段 | 填写内容 |
| --- | --- |
| `domains.zone` | 自己管理的 Cloudflare zone，例如 `example.com` |
| `domains.panel` | 管理域名，例如 `panel.example.com` |
| `domains.subscription` | 订阅域名，例如 `sub.example.com` |
| `domains.proxy` | 代理域名，例如 `us.example.com`；三个服务域名必须不同 |
| `acme.email` | 自己的 ACME 联系邮箱 |
| `images.sui` / `images.caddy` | 已选版本的 `repository@sha256:<64位摘要>`，必须替换示例全零摘要 |
| `cloudflare.zone_id` | 可填写对应 Zone ID；null 时由 acme.sh DNS 插件发现 |

默认安装目录为 `/opt/s-ui`。保留引导生成的 `acme.executable`；端口和网络字段先保持默认，若子网冲突，应先规划不冲突的完整 IPAM 配置。

镜像摘要的取得方式：从 [S-UI Releases](https://github.com/alireza0/s-ui/releases) 和 [Caddy Releases](https://github.com/caddyserver/caddy/releases) 选择明确版本，再查询对应镜像。以下 `VERSION` 必须替换为镜像实际存在的版本标签：

```bash
sudo docker buildx imagetools inspect alireza7/s-ui:VERSION
sudo docker buildx imagetools inspect caddy:VERSION
```

将顶层 `Digest: sha256:...` 分别填写成 `alireza7/s-ui@sha256:...` 和 `caddy@sha256:...`。已有 Docker 若无 buildx，可在 `docker pull repository:VERSION` 后使用 `docker image inspect repository:VERSION --format '{{json .RepoDigests}}'` 取得引用。脚本不自动选择组件版本或追 latest。

```bash
sudo /opt/proxypilot/cli/proxypilot --config /opt/proxypilot/deployment.json validate
sudo /opt/proxypilot/cli/proxypilot --config /opt/proxypilot/deployment.json install --phase prepare
```

完成信号：`PASS 配置校验`，随后 `PASS 安装阶段：prepare`。prepare 检查系统、DNS、端口及网络占用，拉取指定镜像后生成部署。目录已有未纳管内容时停止。从下一阶段开始使用 `/opt/s-ui/runtime/proxypilot` 和 `/opt/s-ui/deployment.json`；自定义安装目录时同步替换路径。

## 4. 分阶段启动与证书签发

先单独启动 Caddy：

```bash
sudo /opt/s-ui/runtime/proxypilot --config /opt/s-ui/deployment.json install --phase web
```

完成信号：`PASS 安装阶段：web`。两个 Web 域名必须通过受信任 HTTPS 检查并返回临时 503。

准备范围限定为对应 zone 的 DNS Edit / Zone Read 的 Cloudflare API Token，在 VPS 的 Bash 终端隐藏输入。不要把值放到命令参数、配置或仓库：

```bash
read -r -s -p 'Cloudflare API Token: ' CF_Token
printf '\n'
export CF_Token
sudo --preserve-env=CF_Token /opt/s-ui/runtime/proxypilot --config /opt/s-ui/deployment.json install --phase cert
unset CF_Token
```

完成信号：`PASS 安装阶段：cert`。Token 由 acme.sh 使用及保存；ProxyPilot 不读取或打印内容。Zone ID 为 null 时由 acme.sh DNS 插件发现 zone，脚本没有额外的 Cloudflare API 自动核验能力。

```bash
sudo /opt/s-ui/runtime/proxypilot --config /opt/s-ui/deployment.json install --phase panel
```

完成信号：`PASS 安装阶段：panel`。

每阶段输出 PASS 后再进行下一阶段；失败原阶段重试。Web 阶段验证两个 HTTPS 域名受信任 TLS 和 503；cert 阶段完成代理证书及 systemd timer；panel 阶段验证回环 HTTP。失败信息隐藏外部工具输出，现场保留在目标目录。

## 5. 初始化面板并发布管理入口

在自己 Mac/Windows 电脑的 SSH 客户端建立隧道（替换主机与用户名；非默认 SSH 端口另加 `-p PORT`）：

```bash
ssh -L 2095:127.0.0.1:2095 operator@HOST
```

打开 `http://127.0.0.1:2095/app/`，完成 S-UI 初始化、更改默认账号密码，将 Trusted Proxies **仅设为配置中的 Caddy 精确 IP**。代理证书路径为 `/app/cert/current/fullchain.pem` 与 `/app/cert/current/key.pem`。配置 TCP 8443 的 TLS 代理入站和客户端；此项由面板完成，不自动生成账号或订阅。

回到 VPS，用 Caddy 交互式命令创建独立凭据哈希，再将 `{"username":"operator","hash":"REPLACE_WITH_GENERATED_BCRYPT_HASH"}` 写入以下文件，并替换用户名和哈希：

```bash
sudo docker compose --project-name proxypilot --project-directory /opt/s-ui -f /opt/s-ui/compose.yaml exec caddy caddy hash-password
sudo install -d -m 700 /opt/proxypilot/private
sudo nano /opt/proxypilot/private/caddy-auth.json
sudo chmod 600 /opt/proxypilot/private/caddy-auth.json
```

若修改了 `project` 字段，上述 Compose 命令同步替换项目名。发布前确认面板初始化、更改默认凭据及 Trusted Proxies 已完成：

```bash
sudo /opt/s-ui/runtime/proxypilot --config /opt/s-ui/deployment.json install --phase publish --auth-file /opt/proxypilot/private/caddy-auth.json --panel-initialized --trusted-proxy-confirmed
```

确认选项记录为操作者确认，不冒充脚本登录验收。Caddy 候选配置先 validate，再原子替换、平滑 reload；保留 previous 文件，失败不自动反复切换。发布后未经认证的管理入口必须返回 401，订阅入口不加 Basic Auth。

## 6. 验收实际代理

在目标机准备连接此入站的独立客户端（例如单独运行的 sing-box 客户端），将其 SOCKS/HTTP 监听 URL、Caddy Basic 凭据和真实订阅 URL 写入权限 600 的 JSON 文件，字段分别为 `proxy`、`panel_basic`（`username:password`）、`subscription_url`。这些内容禁止入库。

```bash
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

accept 验证无凭据 401、有 Caddy 凭据 HTTP 200、订阅 HTTP 200、8443 实际证书及经指定客户端的 HTTPS 200 后才写 `.live`。代理探测禁用 NO_PROXY 绕过，并默认验证目标 TLS。操作者仍需核对独立客户端确实连接本部署入站、出口地址和 S-UI 登录；脚本不解析订阅语义，不把任意 HTTP 200 视为完整人工验收。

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

```bash
bash tests/test_shell.sh
bash tests/test_bootstrap.sh
shellcheck -x proxypilot bootstrap.sh lib/*.sh scripts/*.sh tests/*.sh tests/helpers/fake-tool tests/helpers/bootstrap-tool
```

测试使用真实文件系统、内核文件锁和本地 OpenSSL 证书；Docker/systemd/ACME/网络操作使用故障注入替身。测试也不依赖 Python；ShellCheck 仅用于开发。真实 VPS 的执行入口与验收记录见 [tests/README.md](tests/README.md)。独立 bootstrap 负责新机前置安装；正式 install 仍只检查依赖，不隐式安装软件。脚本不实现旧网络自动迁移或 SSH 加固。

运行入口为 `proxypilot`，功能模块位于 `lib/`：配置与公共操作、分阶段安装、证书、诊断验收、备份升级回滚分别维护。初始化保留的 Python 静态测试不计入 Bash 版本验收；生产运行和上述测试均不依赖 Python。已有旧部署的运行副本不会自动替换或接管。

实现接口依据 [S-UI Compose](https://github.com/alireza0/s-ui/blob/main/docker-compose.yml)、[acme.sh install-cert](https://github.com/acmesh-official/acme.sh#3-install-the-certificate-to-apachenginx)、[Caddy reload](https://caddyserver.com/docs/command-line#caddy-reload)；配置模板仅供查看，以渲染器输出为准。
