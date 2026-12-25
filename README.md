# workstation

个人工作机配置、工具、脚本与环境维护手册。

## 目录约定

- **按主题建子目录**：每个主题独立一个全小写连字符目录（如 `ssh/`、`wsl-mihomo/`），同一主题的文档、配置模板和脚本放在一起。
- **不预建空目录**：有实际文件时再新建对应主题目录。
- **敏感信息隔离**：涉及本机密钥、口令、订阅链接或内网地址的文件，在推送远端前需脱敏或通过 `.gitignore` 排除。

## 主题索引

| 主题目录 | 说明 | 主要文件 |
| --- | --- | --- |
| [`ssh/`](ssh/) | WSL / desktop / laptop 三机 SSH 配置、使用与维护 | [ssh-three-machines-tutorial.md](ssh/ssh-three-machines-tutorial.md) |
| [`wsl-chrome/`](wsl-chrome/) | WSL2 Linux Chrome 顶部系统标题栏排查、长期防重置与启动封装 | [wsl-chrome-titlebar-guide.md](wsl-chrome/wsl-chrome-titlebar-guide.md)、[chrome-launcher.sh](wsl-chrome/chrome-launcher.sh) |
| [`wsl-mihomo/`](wsl-mihomo/) | Win11 + WSL2 独立分流、mihomo 代理部署与防泄漏诊断 | [win11-wsl2-mihomo-guide.md](wsl-mihomo/win11-wsl2-mihomo-guide.md)、[wsl-mihomo-doctor.sh](wsl-mihomo/wsl-mihomo-doctor.sh) |
