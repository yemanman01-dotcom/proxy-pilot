# 旧版 DNS-01 手工分阶段安装

适用于旧版部署。全新安装请使用 README 中的自动 HTTP-01 向导。

## 2. 在 VPS 下载并执行首次引导

先 SSH 登录 VPS，在其终端完整执行以下两个代码块。root 用户可省略 `sudo`。

```bash
sudo apt-get update && sudo apt-get install -y ca-certificates curl tar gzip
```

```bash
bash <<'PILOT_DOWNLOAD'
set -euo pipefail
pilot_version=v0.1.3-dev.1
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

引导准备基础工具、Docker/Compose、固定版本 acme.sh，并生成权限 600 的 `/opt/proxypilot/deployment.json`。固定命令入口为 `/opt/proxypilot/cli/proxypilot`；已有兼容的 Docker 会复用，已有配置和不同版本的入口不自动覆盖。此时尚未申请证书或启动代理服务。重跑、源码下载和 SCP 备用路径见 [首次引导说明](bootstrap.md)。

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

`validate` 只校验配置结构和字段约束，示例域名和全零摘要也能通过。执行 `prepare` 前请确认已替换上述示例值。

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
sudo docker compose --project-name proxypilot --project-directory /opt/s-ui -f /opt/s-ui/compose.yaml exec caddy caddy hash-password --algorithm bcrypt
sudo install -d -m 700 /opt/proxypilot/private
sudo nano /opt/proxypilot/private/caddy-auth.json
sudo chmod 600 /opt/proxypilot/private/caddy-auth.json
```

若修改了 `project` 字段，上述 Compose 命令同步替换项目名。发布前确认面板初始化、更改默认凭据及 Trusted Proxies 已完成：

```bash
sudo /opt/s-ui/runtime/proxypilot --config /opt/s-ui/deployment.json install --phase publish --auth-file /opt/proxypilot/private/caddy-auth.json --panel-initialized --trusted-proxy-confirmed
```

确认选项记录为操作者确认，不冒充脚本登录验收。Caddy 候选配置先 validate，再原子替换、平滑 reload；保留 previous 文件，失败不自动反复切换。发布后未经认证的管理入口必须返回 401，订阅入口不加 Basic Auth。
