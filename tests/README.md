# 测试与真实主机验收

运行 `bash tests/test_shell.sh`，不需要 Python。覆盖交互规划、取消安装、非默认端口、规划 IP 与 DNS 不符、配置和隔离端口、安装重入和既有数据保护、分阶段安装及已安装运行副本的 ACME 回调、完整 A/AAAA 核对、网络重叠、互斥及子进程继承锁、备份失败恢复、备份篡改/越界链接拒绝、配套数据库回滚、升级失败停机、doctor 无写入和脱敏、凭据权限、证书链/域名/密钥匹配、首次证书发布不重启和失败保留旧证书。

首次引导另运行 `bash tests/test_bootstrap.sh`。14 组测试覆盖安装包白名单与解压后的 CLI、ACME 代码准备与重跑校验、含链接的归档拒绝、下载失败停止、长版本表解析、候选版本查询失败停止、精确 Docker 包版本安装、已有 Docker 复用及旧版拒绝、冲突运行时保护、已有配置与固定运行入口保留，以及引导串联与失败现场保留。APT、下载、Docker、systemd 使用替身，系统文件操作限定在临时目录；没有在开发机安装这些软件。

开发静态检查：`shellcheck -x proxypilot install.sh bootstrap.sh lib/*.sh scripts/*.sh tests/*.sh tests/helpers/fake-tool tests/helpers/bootstrap-tool`。测试优先使用系统 flock；Mac 无 flock 时使用仅供测试的 Perl 适配器调用真实内核 flock。Mac 的 `/dev/fd` 设备号与 Linux 不同，因此 Mac 验证描述符继承和互斥，生产继承锁的设备号/inode 身份检查仍需在 Ubuntu 验证。Perl 不属于生产依赖。

真实 OpenSSL 证书在临时目录生成并删除，仅用于功能与互操作验证。Docker、systemd、ACME、DNS 和远端 TLS 连接使用替身，分阶段测试替换系统前置检查与 timer 安装：本地测试不证明 Docker、ACME 签发或代理在 VPS 上可用。初始化保留的 Python 静态测试不计入 Bash 版本验证。`.github/workflows/test.yml` 在 Ubuntu 24.04 运行 Bash 检查及安装包校验，覆盖 Linux 的真实锁继承身份检查；CI 通过也不等于真实 VPS 验收。

真实 VPS 验收尚未执行。新机先按 docs/bootstrap.md 验证上传、校验、bootstrap 和只读复查，再按根目录 README，在 Ubuntu 24.04 新空目录依次执行 prepare/web/cert/panel/publish/accept，记录每阶段退出码、doctor 脱敏 JSON、镜像 digest 和操作时间，所有记录放在 Git 外。

目标机还必须验证：

1. 独立 SSH 密钥和恢复通道；公网不能连接 2095/2096，8443 只开放 TCP。
2. Web 两个域名受信任 TLS/503，之后正式管理入口 401；独立 S-UI 登录、Caddy 登录和真实订阅内容。
3. acme.sh HTTP-01 无凭据正常签发，续期 timer 有下次执行时间；首次发布没有重启 S-UI。
4. 独立客户端连接本部署 8443，核对出口与订阅可导入，再执行 accept。不要仅凭客户端 HTTP 200 推断入站映射正确。
5. 维护窗口中验证有效续期、错误域名/错密钥拒绝、签发失败可接续，以及已有 .live 时仅一次重启；失败回退文件后保留现场。
6. 指定 digest 升级、模拟数据库迁移并配套回滚；重建后重新登录、订阅、8443 TLS、独立实际流量验收。
7. 非空旧部署只读停止、端口冲突和 IPAM 缺失停止，旧数据与 SSH 入口保留。

未经上述真实验收，不标记生产可用。
