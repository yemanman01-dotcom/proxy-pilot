# install

分阶段安装与接续：prepare → web → cert → panel → publish。阶段前置条件失败即停止，既有未纳管目录不覆盖。SSH、系统软件安装和面板初始化为人工步骤。Bash 实现：lib/install.sh；证书模块：lib/certificates.sh。

本地测试通过，真实 Docker/VPS 验收未完成。用法与限制见根目录 README。
