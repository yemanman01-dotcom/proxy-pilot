# 新 VPS：GitHub 下载 → 安装前置 → 本机配置

适用于刚交付、已能 SSH 登录的 Ubuntu 24.04 amd64/arm64 VPS。VPS 需要可访问 GitHub 及下载域名、Ubuntu/Docker 软件源和镜像仓库。无需先装 Python、Git 或 jq，也不需要 GitHub 登录、Token 或 GitHub SSH 密钥。

## 1. 在 VPS 直接下载公开安装包

推荐执行 [README 第 2 节](../README.md) 的完整代码块：准备 curl → 下载固定开发版 `v0.1.2-dev.1` 的安装包及摘要 → 校验 → 解压 → 执行引导。该代码块在全新的临时目录操作，不覆盖已有下载目录，失败时停止。

下载地址为该版本的 GitHub Release Assets，安装包名为 `proxypilot.tar.gz`，摘要文件名为 `proxypilot.tar.gz.sha256`。首次引导成功后，后续命令统一使用固定路径 `/opt/proxypilot/cli/proxypilot`，不依赖临时下载目录。

安装包采用源码白名单，仅包含 Bash/jq 模块、引导入口、示例和说明，不包含本机配置、凭据、Python 原型、数据库或备份。

完成信号：下载目录中有安装包及对应 `.sha256` 文件。若采用分步下载，以下第 2、3 节在该目录执行；若已完整执行 README 下载代码块，则直接进入第 4 节。

## 2. 在 VPS 校验并解压

```bash
sha256sum -c proxypilot.tar.gz.sha256
test ! -e proxy-pilot && tar -xzf proxypilot.tar.gz --no-same-owner
```

输出 `proxypilot.tar.gz: OK`，且得到 `proxy-pilot/bootstrap.sh`。已有 `proxy-pilot` 目录时停止，避免覆盖旧文件；可改到新的空目录解压。摘要用于发现下载损坏，与安装包来自同一 Release，不是独立来源认证。

## 3. 执行首次引导

```bash
sudo bash proxy-pilot/bootstrap.sh
```

默认工作目录为 `/opt/proxypilot`，与代理部署目录 `/opt/s-ui` 分离。脚本按顺序执行：

1. 安装 curl、CA、jq、dig、OpenSSL、flock、timeout、iproute2、tar、nano 等基础工具。
2. 新机从 Docker 官方 apt 软件源解析具体包版本，按精确版本安装 Docker Engine 28+ 与 Compose，记录选择和实际安装版本；已有可用 Docker/Compose 则复用。已有旧版、故障或冲突运行时会停止，不自动卸载或升级。
3. 下载 acme.sh **3.1.8** 完整源码与 Cloudflare DNS 插件到 `/opt/proxypilot/tools/acme.sh/3.1.8/`，记录归档摘要和代码校验清单。仅准备代码，此时不申请证书、不安装 cron、不修改 Shell profile。
4. 将 Bash 入口和模块固定到 `/opt/proxypilot/cli/`，生成权限 600 的 `/opt/proxypilot/deployment.json`，自动填写 acme.sh 路径；已有配置保留原样，不同版本运行入口不自动覆盖。

完成信号：`PASS 首次引导依赖检查`。这只表示前置就绪，尚未启动 Caddy/S-UI 或验收代理。

只读复查入口：

```bash
sudo bash proxy-pilot/bootstrap.sh --check
```

失败后先修复对应网络或软件源，再重跑同一命令；已安装内容和 `.bootstrap-*` 现场保留。引导使用目录锁；若进程被强制终止，确认它已经退出后，才可手工 `rmdir /opt/proxypilot/.bootstrap.lock`。

## 4. 填写本机配置并进入原有安装阶段

```bash
sudo nano /opt/proxypilot/deployment.json
sudo /opt/proxypilot/cli/proxypilot --config /opt/proxypilot/deployment.json validate
sudo /opt/proxypilot/cli/proxypilot --config /opt/proxypilot/deployment.json install --phase prepare
```

填写 zone、panel/sub/proxy 三个域名、ACME 邮箱和两个已核验镜像 digest；全零 digest 必须替换。DNS A/AAAA 应已指向该 VPS。真实值仅保存在 VPS 配置中，不写回源码或安装包。此阶段不需要 Cloudflare Token；后续 cert 阶段才经环境传给 acme.sh。

完成信号：`PASS 配置校验`，随后 `PASS 安装阶段：prepare`。后续直接按根目录 README 的 web → cert → panel → publish → accept 操作；prepare 已将固定 Bash 运行副本保存到 `/opt/s-ui/runtime/`。

## 原理说明及手工调整

`bootstrap.sh` 独立于正式 CLI，不依赖尚未安装的 jq；下载失败不会继续后续阶段。它只准备明确列出的工具和初始配置，SSH 入口和既有部署保持原样。Docker 软件源及安装方式依据 [Docker 官方 Ubuntu 安装说明](https://docs.docker.com/engine/install/ubuntu/)，ACME 版本依据 [acme.sh 3.1.8](https://github.com/acmesh-official/acme.sh/releases/tag/3.1.8)。

可通过 `--prefix /opt/another-proxypilot` 更改引导目录，后续配置路径相应调整。代理安装目录仍由 deployment.json 的 `host.install_dir` 决定。

### 源码归档备用入口

GitHub 也提供公开 tag 源码归档。源码下载同样不需要 Git：

```bash
bash <<'PILOT_SOURCE'
set -euo pipefail
pilot_source_dir=$(mktemp -d "$HOME/proxy-pilot-source.XXXXXX")
curl --fail --location --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 180 \
  https://github.com/yemanman01-dotcom/proxy-pilot/archive/refs/tags/v0.1.2-dev.1.tar.gz \
  -o "$pilot_source_dir/source.tar.gz"
tar -xzf "$pilot_source_dir/source.tar.gz" -C "$pilot_source_dir" --strip-components=1 --no-same-owner
sudo bash "$pilot_source_dir/bootstrap.sh"
PILOT_SOURCE
```

### SCP 备用入口

若电脑已下载安装包，也可以使用 `scp proxypilot.tar.gz proxypilot.tar.gz.sha256 operator@HOST:~/` 上传后按第 2、3 节执行。开发者可在源码目录运行 `bash scripts/package.sh` 生成同样布局的白名单安装包。上传只解决脚本传输，VPS 仍须访问依赖软件源。

本地故障注入测试不替代真实 Ubuntu/VPS 端到端验收。
