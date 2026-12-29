# Win11 + WSL2 双端独立分流与 AI 防风控部署指南

---

## 一、 用户背景、核心诉求与架构设计

### 1. 环境说明
* **宿主机**：Windows 11
* **虚拟机**：VMware Ubuntu 22，**桥接模式**（保持物理路由器直连，不受宿主机与 WSL2 代理影响）
* **子系统**：WSL 3.x / WSL2，Ubuntu 24.04（支持「WSL 设置」图形应用，网络模式含 `None` / `NAT` / `Mirrored` / `Consomme`）
* **节点分工**：
  * **海外专线节点（当前以美国节点为例）**：按流量计费的固定稳定海外节点，支持任意协议（VLESS、Hysteria2、Trojan、Shadowsocks、VMess 等）及任意地区（美/日/新/欧等），以“一节点一文件”独立管理，主用于 AI 及其他需要独立干净出口的业务。
  * **日常视频节点**：在 Win11 `v2rayN` 中按需更换的高流量节点，用于日常视频与大流量上网。

### 2. 核心诉求
* **业务严格分流**：
  * 美国 AI 节点仅服务于 **Gemini、ChatGPT、Claude、Grok** 的网页访问与套餐办理，以及 **`claude` / `codex` / `agy` / `grok` 等 CLI 工具**（并支持平滑扩展任意本地 CLI 与桌面应用）。
  * 日常大流量浏览（YouTube、Facebook、普通网页、软件下载等）全部留在 **Win11 宿主机**处理。
* **零误伤 VMware**：Win11 `v2rayN` 仅监听本机回环且关闭 TUN，WSL2 采用独立 NAT 网络栈，完全不影响 VMware Ubuntu 22 桥接网络。
* **严防 AI 跨区风控**：确保 WSL2 Ubuntu 24.04 的网络出口、DNS、IPv6、系统时区、系统语言、WebRTC、地理定位与 UTC 系统时钟等多维指纹**完全对齐美国节点**，避免触发账号风控。
* **省心低维护与高扩展**：
  * WSL2 中不引入日常视频节点，非 AI 流量默认直连（`MATCH,DIRECT`）走 Win11 物理网卡，`apt` / `pip` / `npm` 国内镜像 0 消耗美国节点流量。
  * 多节点采用 `/etc/mihomo/nodes.d/*.yaml` 模块化管理，增删节点零触碰主配置 `config.yaml`。
  * CLI 通过独立垫片目录 `~/.local/mihomo-shims` + fail-closed 执行器按需注入代理，同时单独封装 `git` 使用北京时间（`+0800`），兼顾开发习惯与海外环境隔离。
  * 可选部署 `mihomo-trafficd` + `mihomo-traffic`，按节点/日/月/进程持久化统计代理用量（自动剔除 `DIRECT`），并支持命令行一眼查看当前活跃连接。

### 3. 架构分工总览

| 运行环境 | 网络模式 | 代理软件与核心机制 | 使用节点 | 承载业务 |
| :--- | :--- | :--- | :--- | :--- |
| **Win11 宿主机** | 物理网卡 | **v2rayN**（PAC / 绕过大陆，**关闭 TUN**，仅监听 `127.0.0.1`） | **日常视频节点** | 日常浏览器、YouTube、Facebook、安装包下载 |
| **VMware Ubuntu 22** | 桥接模式 | 无（直连物理路由器） | 无 | 独立运行，互不干扰 |
| **WSL2：Linux Chrome** | NAT + TUN | **mihomo**（按进程名整进程锁定至 `PROXY`）+ `/usr/local/bin/chrome` 静默启动 | **海外专线节点**（`PROXY` 策略组） | 四大 AI 网页、套餐办理及需要干净出口的网页 |
| **WSL2：CLI 及扩展本地应用** | NAT + TUN | **mihomo**（通用 HTTP 入站 `local-http` `127.0.0.1:20809` + 域名兜底）+ `~/.local/mihomo-shims` 垫片 | **海外专线节点**（`PROXY` 策略组） | `claude`、`codex`、`agy`、`grok` 及任意新增 AI/非 AI 应用 |
| **WSL2：Git 与其他流量** | NAT + TUN | **mihomo**（`MATCH,DIRECT` 直连）+ `~/.local/bin/git` 独立北京时间封装 | 无（走 Win11 物理网卡） | `apt`/`pip`/`npm` 国内镜像、Ubuntu 安全更新、`git`（`+0800`）与本地开发 |

---

## 二、 准备工作：软件官方下载清单

建议**全部在 Win11 浏览器（走日常视频节点）中下载**，保存到 Windows 默认的 `下载（Downloads）` 文件夹，后续在 WSL2 内直接读取安装，**0 消耗美国 AI 节点流量**。

| 软件名称 | 官方下载链接 | 选包说明 |
| :--- | :--- | :--- |
| **v2rayN**（Win11 端，已有可跳过） | [v2rayN GitHub Releases](https://github.com/2dust/v2rayN/releases) | 下载最新正式版中的 `v2rayN-windows-64-With-Core.zip` |
| **mihomo**（WSL2 代理内核） | [mihomo GitHub Releases](https://github.com/MetaCubeX/mihomo/releases) | 找最新**正式版**（不带 `Alpha` 字样），展开底部 `Assets` → 点击 `Show all assets`，下载 `mihomo-linux-amd64-vX.X.X.gz`（通用兼容可选 `compatible` 版本，切勿选 `arm64`） |
| **Google Chrome**（Linux 版） | [Google Chrome 官网](https://www.google.com/chrome/) | 点击「下载 Chrome」→ 选择 **64 位 .deb（适用于 Debian/Ubuntu）**，得到 `google-chrome-stable_current_amd64.deb` |

---

## 三、 分步部署指南（优先使用图形界面）

### 第 1 步：Win11 宿主机配置（v2rayN 与系统时间校验）

1. 打开 **v2rayN**，选中当前的**日常视频节点**。
2. 在主界面底部确认以下三项：
   * **系统代理**：选择 `自动配置系统代理`（PAC 模式）。
   * **路由**：选择 `绕过大陆`。
   * **启用 Tun** 开关保持**关闭**。
3. 点击顶部菜单 **设置 → 参数设置 → Core: 基础设置**，确认**未勾选**「允许来自局域网的连接」并保存（保证仅监听 `127.0.0.1`，不向 VMware 或局域网暴露端口）。
4. 确认 Win11 系统时间与时区准确：打开 **设置 → 时间和语言 → 日期和时间**，确认时区为 `(UTC+08:00) 北京，重庆，香港特别行政区，乌鲁木齐` 且开启**自动设置时间**（WSL2 启动时通过 Hyper-V 直接向 Win11 宿主机同步 UTC 时钟）。

* **本步验证**：
  * Win11 浏览器可正常打开 YouTube；
  * 在 Win11 PowerShell 执行以下命令（兼容 PowerShell 5.1）：
    ```powershell
    # 1. 核对宿主机本地时间（北京时间）与真实 UTC 时间（应比北京时间慢 8 小时）
    Get-Date
    (Get-Date).ToUniversalTime()

    # 2. 确认 v2rayN 仅监听 127.0.0.1（示例端口 10808/10809，可按你的实际端口核对）
    Get-NetTCPConnection -State Listen | Where-Object { $_.LocalPort -in 10808,10809 } | Format-Table LocalAddress,LocalPort,OwningProcess
    ```
  * VMware Ubuntu 22 终端执行 `ping -c 3 223.5.5.5`，确认桥接网络正常连通。

---

### 第 2 步：WSL2 网络与隔离配置（「WSL 设置」图形界面 + `.wslconfig`）

1. 点击 Windows 开始菜单，搜索并打开 **WSL 设置**（WSL Settings）应用。
2. 在左侧菜单点击 **网络（Networking）**，逐项设置为：
   * **网络模式（Networking mode）**：选择 `NAT`（不要选择 `Mirrored` 或 `Consomme`）。
   * **自动代理（Auto proxy）**：**关闭**（防止 Win11 代理环境变量注入 WSL2）。
   * **DNS 隧道（DNS tunneling）**：**关闭**。
   * **localhost 转发（Localhost forwarding）**：**关闭**（防止 WSL2 监听端口暴露至 Win11 回环或引发端口冲突；如确需从 Win11 访问 WSL 开发端口可保持开启，但必须确保 `mihomo` 已配置强 `secret`）。
3. 配置内核级禁用 IPv6（仅限 NAT 模式）：
   * **图形界面**（若当前版本提供）：在左侧菜单进入 **可选功能（Optional features）** / **开发人员**，在 **内核命令行（Kernel command line）** 填入 `ipv6.disable=1`。
   * **直接核对 `%USERPROFILE%\.wslconfig`**（推荐，图形界面部分版本无此项）：打开 `C:\Users\<你的Win11用户名>\.wslconfig`，确保 `[wsl2]` 节下包含以下配置且**无重复键**（若已有内存/CPU 等自定义项请保留合并；切勿用记事本误存为 `.wslconfig.txt`）：
     ```ini
     [wsl2]
     networkingMode=nat
     autoProxy=false
     dnsTunneling=false
     localhostForwarding=false
     kernelCommandLine=ipv6.disable=1
     ```
4. 打开 Windows PowerShell，冷重启 WSL2 使配置生效：
   ```powershell
   wsl --shutdown
   ```

* **本步验证**：等待约 5 秒后重新打开 WSL2 Ubuntu 24.04 终端，执行：
  ```bash
  wslinfo --networking-mode
  grep -o 'ipv6.disable=1' /proc/cmdline
  env | grep -i proxy
  ip -6 addr
  ```
  确认第 1 行输出 `nat`，第 2 行输出 `ipv6.disable=1`，后两行命令**均无任何输出**。

---

### 第 3 步：安装 mihomo、Linux Chrome 与基础依赖（零美国节点流量）

在 WSL2 Ubuntu 24.04 终端中执行（将 `你的Win11用户名` 替换为实际的 Windows 用户名）：

```bash
(
  set -euo pipefail
  WIN_USER="你的Win11用户名"

  # 1. 解压并安装 mihomo 核心（校验只匹配到 1 个压缩包，防止新旧版本被拼接损坏）
  shopt -s nullglob
  pkgs=(/mnt/c/Users/"${WIN_USER}"/Downloads/mihomo-linux-amd64-*.gz)
  if [[ ${#pkgs[@]} -ne 1 ]]; then
    echo "ERROR: 在 Downloads 中匹配到 ${#pkgs[@]} 个 mihomo 压缩包（请只保留 1 个或手动指定精确文件名）" >&2
    printf '  %s\n' "${pkgs[@]}" >&2
    exit 1
  fi
  tmp_bin="$(mktemp)"
  trap 'rm -f "$tmp_bin"' EXIT
  gunzip -c "${pkgs[0]}" > "$tmp_bin"
  sudo install -m 0755 "$tmp_bin" /usr/local/bin/mihomo
  sudo mkdir -p /etc/mihomo/nodes.d

  # 2. 更新软件索引并安装基础依赖（中文字体、默认浏览器工具、网络检测与 Python3）
  sudo apt update
  sudo apt install -y fonts-noto-cjk xdg-utils curl python3 netcat-openbsd

  # 3. 安装官方 Linux 版 Google Chrome（使用本地 .deb，自动补齐图形依赖）
  sudo apt install -y "/mnt/c/Users/${WIN_USER}/Downloads/google-chrome-stable_current_amd64.deb"
)
```
*(安装 `fonts-noto-cjk` 可防止 WSL Chrome 显示中文 AI 回复时出现方块乱码，同时不影响 `en-US` 语言指纹。)*

* **本步验证**：执行以下命令，均可正常打印版本号：
  ```bash
  mihomo -v && google-chrome --version
  ```

---

### 第 4 步：WSL2 Ubuntu 基础防风控加固、精准时钟/时区同步与 3 层锁定默认浏览器

1. **配置 `/etc/wsl.conf`（启用 `systemd`、禁止自动覆写 DNS、禁止 Windows 覆写时区）**：
   > 若你同时配置了 `generateHosts=false`，请务必确认 `/etc/hosts` 包含 `127.0.0.1 localhost` 与当前主机名映射，避免 OAuth 回调或 `sudo` 异常。

   ```bash
   sudo tee /etc/wsl.conf >/dev/null << 'EOF'
   [boot]
   systemd=true

   [network]
   generateResolvConf=false

   [time]
   useWindowsTimezone=false
   EOF
   ```
   *(WSL 默认开启 `useWindowsTimezone=true`，每次重启会把 Windows 的 `Asia/Shanghai` 覆盖写回 Linux；显式设为 `false` 才能持久保持美国时区。)*

2. **在 Windows PowerShell 中冷重启 WSL2 使 `systemd` 生效**：
   ```powershell
   wsl --shutdown
   ```
   等待 5 秒后重新打开 WSL2 Ubuntu 24.04 终端。

3. **禁用冲突服务、固定 DNS、静态配置美国时区与美式英语 Locale**：
   > 时区请按当前活跃海外节点所在城市选择：美西（洛杉矶/圣何塞）用 `America/Los_Angeles`，美东（纽约/弗吉尼亚）用 `America/New_York`，美中（芝加哥/达拉斯）用 `America/Chicago`，日本用 `Asia/Tokyo`，新加坡用 `Asia/Singapore`（以下均以美西洛杉矶为例）。
   > **时钟避坑说明**：请使用静态软链方式写入 `/etc/localtime` 并通过冷重启让 Hyper-V 同步 UTC，避免在运行态调用 `timedatectl set-timezone` 触发 Linux 内核首次时区偏移校正（+8 小时 UTC 跳变）；同时禁用 `systemd-timesyncd`，避免与 Hyper-V 宿主机时钟同步冲突。

   ```bash
   # 1. 关闭 systemd-resolved，让 mihomo TUN 干净接管 UDP/TCP 53；固定静态 resolv.conf
   sudo systemctl disable --now systemd-resolved.service 2>/dev/null || true
   sudo rm -f /etc/resolv.conf
   echo "nameserver 1.1.1.1" | sudo tee /etc/resolv.conf >/dev/null

   # 2. 关闭 systemd-timesyncd，统一交由 Hyper-V 同步宿主机精确 UTC
   sudo systemctl disable --now systemd-timesyncd.service 2>/dev/null || true

   # 3. 静态写入美国节点城市时区（不动态调用 timedatectl set-timezone）
   sudo ln -snf /usr/share/zoneinfo/America/Los_Angeles /etc/localtime
   echo "America/Los_Angeles" | sudo tee /etc/timezone >/dev/null

   # 4. 系统语言设为 en_US.UTF-8（仅设 LANG，不强制写入全局 LC_ALL）
   sudo locale-gen en_US.UTF-8
   sudo update-locale LANG=en_US.UTF-8

   # 5. 在 /etc/environment 中写入非交互/GUI 兜底变量（幂等去重）
   grep -q '^TZ=' /etc/environment 2>/dev/null || echo 'TZ="America/Los_Angeles"' | sudo tee -a /etc/environment >/dev/null
   grep -q '^BROWSER=' /etc/environment 2>/dev/null || echo 'BROWSER="/usr/bin/google-chrome"' | sudo tee -a /etc/environment >/dev/null
   sudo awk '!seen[$0]++' /etc/environment | sudo tee /etc/environment.tmp >/dev/null && sudo mv /etc/environment.tmp /etc/environment
   ```

4. **3 层锁定默认浏览器为 WSL2 Linux Chrome**（规避 WSLg 下 `xdg-settings` 报 `unknown desktop environment` 的问题，防止 CLI OAuth 登录弹去 Win11 浏览器导致跨区风控）：
   ```bash
   # 第 1 层：锁定 XDG MIME 关联（写入 ~/.config/mimeapps.list，不依赖完整桌面环境）
   xdg-mime default google-chrome.desktop x-scheme-handler/http x-scheme-handler/https text/html

   # 第 2 层：锁定 Debian/Ubuntu 系统级默认浏览器（控制 sensible-browser）
   sudo update-alternatives --set x-www-browser /usr/bin/google-chrome-stable

   # 第 3 层：BROWSER 环境变量在第 7 步统一写入 ~/.zshrc 与 ~/.bashrc
   ```
   > **OAuth 兜底提醒**：极少数 CLI 会检测 WSL 环境并尝试直接拉起 Win11 浏览器。若遇到这种情况，**切勿在 Win11 浏览器中完成授权**，直接复制终端打印的授权链接到 WSL Linux Chrome 中打开即可。

5. **再执行一次冷重启，使静态时区与 Hyper-V 精确 UTC 彻底对齐**：
   在 Windows PowerShell 执行 `wsl --shutdown`，5 秒后重新打开 Ubuntu 24.04。

* **本步验证**：
  ```bash
  timedatectl status
  date -u && date
  locale | grep '^LANG='
  xdg-mime query default x-scheme-handler/https
  ```
  确认：`Time zone` 为 `America/Los_Angeles`，`Universal time` 与 `RTC time` 一致且等于当前真实 UTC（北京时间减 8 小时），`System clock synchronized: yes`，`LANG=en_US.UTF-8`，默认处理器为 `google-chrome.desktop`。

---

### 第 5 步：WSL2 Linux Chrome 防风控配置与 `chrome` 静默后台启动封装

1. **写入 Chrome 系统级防泄漏托管策略**（无需插件，更新或重启 Chrome 均持续生效）：
   ```bash
   sudo mkdir -p /etc/opt/chrome/policies/managed
   sudo tee /etc/opt/chrome/policies/managed/anti_leak.json >/dev/null << 'EOF'
   {
     "WebRtcIPHandling": "disable_non_proxied_udp",
     "DnsOverHttpsMode": "off",
     "DefaultGeolocationSetting": 2,
     "NetworkPredictionOptions": 2
   }
   EOF
   sudo chmod 0644 /etc/opt/chrome/policies/managed/anti_leak.json
   ```
   * **策略说明**：禁止 WebRTC 探测非代理 UDP 真实 IP；关闭浏览器自带 DoH（统一交由 `mihomo` TUN Fake-IP 接管）；全局拒绝 HTML5 定位（值 `2`）；关闭网页预加载（值 `2`）避免后台意外探测。

2. **封装 `chrome` 静默后台启动脚本（`/usr/local/bin/chrome`）**：
   直接运行 `google-chrome` 会在终端输出大量 WSLg/GPU 日志并占用前台会话；通过 `setsid -f` 封装后，直接输入 `chrome` 或 `chrome 'https://ipinfo.io'` 即可后台静默启动、无终端日志，且关闭终端后浏览器窗口不会退出：
   ```bash
   sudo tee /usr/local/bin/chrome >/dev/null << 'EOF'
   #!/usr/bin/env bash
   set -euo pipefail
   setsid -f /usr/bin/google-chrome "$@" </dev/null >/dev/null 2>&1
   EOF
   sudo chmod 0755 /usr/local/bin/chrome
   ```

3. **在 Chrome 图形界面中设置首选语言**：
   * 在 WSL2 终端运行 `chrome` 打开浏览器窗口。
   * 点击右上角 **⋮ → Settings → Languages**（设置 → 语言）。
   * 确保 **Preferred languages（首选语言）** 中 `English (United States)` 排在**第一位**。
   * *说明*：WSL Chrome 专用于四大 AI，将界面/请求头首选语言设为 `en-US` 可降低新号注册、绑卡或共享 IP 下的多维异地风险，完全不影响用中文提问与阅读中文回复。

4. **Claude 网页端隐私设置（首次登录时核对）**：
   * 首次在 WSL Chrome 登录 Claude 后，访问 `https://claude.ai/settings/data-privacy-controls`（`Settings → Privacy`），若页面显示 **Location metadata** 开关则将其关闭（部分账号计划或界面版本不展示此开关，本地 Chrome 的 `DefaultGeolocationSetting: 2` 已全局屏蔽浏览器定位）。

* **本步验证**：在 WSL Chrome 地址栏输入 `chrome://policy` 回车，确认上述 4 条策略的状态均为 `OK`。

---

### 第 6 步：配置 mihomo（`nodes.d/*.yaml` 模块化多节点架构）并开机自启

为方便后续管理多个不同协议、不同地区的节点（如美国 VLESS、日本 Hysteria2、新加坡 Trojan 等），节点配置与主规则配置完全解耦：每个节点独立存放在 `/etc/mihomo/nodes.d/*.yaml`，`mihomo.service` 启动前自动调用 `/usr/local/bin/mihomo-build-nodes` 聚合成 `/etc/mihomo/nodes.yaml`，由 `config.yaml` 通过 `proxy-providers`（`local-nodes`）加载至 `PROXY` 策略组。

#### 1. 安装自动节点聚合脚本 `/usr/local/bin/mihomo-build-nodes`
零第三方依赖（仅使用系统自带 Python 3），自动按文件名排序聚合 `/etc/mihomo/nodes.d/*.yaml`，支持单节点对象写法（`name: ...`）、列表写法（`- name: ...`）或带 `proxies:` 头的写法，严格保留嵌套缩进，并自动继承 `/etc/mihomo` 目录组权限以便普通用户运行诊断脚本：

```bash
sudo tee /usr/local/bin/mihomo-build-nodes >/dev/null << 'EOF'
#!/usr/bin/env python3
"""Aggregate /etc/mihomo/nodes.d/*.yaml into /etc/mihomo/nodes.yaml (zero third-party deps)."""
import glob
import os
import re
import sys

NODES_DIR = sys.argv[1] if len(sys.argv) > 1 else "/etc/mihomo/nodes.d"
OUT_FILE = sys.argv[2] if len(sys.argv) > 2 else "/etc/mihomo/nodes.yaml"

files = sorted(glob.glob(os.path.join(NODES_DIR, "*.yaml")))
if not files:
    sys.stderr.write(f"[mihomo-build-nodes] ERROR: No *.yaml files found in {NODES_DIR}\n")
    sys.exit(1)

entries = []
for path in files:
    raw_lines = open(path, encoding="utf-8").read().splitlines()
    for lineno, raw in enumerate(raw_lines, 1):
        if "\t" in raw and not raw.lstrip().startswith("#"):
            sys.stderr.write(f"[mihomo-build-nodes] ERROR: Tab indentation is not allowed in YAML ({path}:{lineno})\n")
            sys.exit(1)
    body = [l.rstrip() for l in raw_lines if l.strip() and not l.lstrip().startswith("#")]
    if not body:
        continue
    if re.match(r"^\s*proxies\s*:\s*(#.*)?$", body[0]):
        body = body[1:]
        if not body:
            continue

    base_indent = min(len(l) - len(l.lstrip(" ")) for l in body)
    norm = [l[base_indent:] for l in body]

    if norm[0].startswith("- "):
        entries.append(f"  # source: {os.path.basename(path)}")
        for l in norm:
            entries.append("  " + l)
    else:
        entries.append(f"  # source: {os.path.basename(path)}")
        entries.append("  - " + norm[0])
        for l in norm[1:]:
            entries.append("    " + l)

if not entries:
    sys.stderr.write(f"[mihomo-build-nodes] ERROR: All *.yaml files in {NODES_DIR} are empty\n")
    sys.exit(1)

out_dir = os.path.dirname(os.path.abspath(OUT_FILE))
tmp_file = OUT_FILE + ".tmp"
with open(tmp_file, "w", encoding="utf-8", newline="\n") as f:
    f.write("# Auto-generated by /usr/local/bin/mihomo-build-nodes. DO NOT EDIT DIRECTLY.\n")
    f.write("# Edit files in /etc/mihomo/nodes.d/*.yaml instead.\n")
    f.write("proxies:\n")
    f.write("\n".join(entries) + "\n")

try:
    dir_gid = os.stat(out_dir).st_gid
    os.chown(tmp_file, -1, dir_gid)
except PermissionError:
    pass
os.chmod(tmp_file, 0o640)
os.replace(tmp_file, OUT_FILE)
print(f"[mihomo-build-nodes] Built {OUT_FILE} from {len(files)} file(s).")
EOF
sudo chmod 0755 /usr/local/bin/mihomo-build-nodes
```

#### 2. 从 Win11 v2rayN 抄录节点参数并创建节点文件
在 Win11 的 v2rayN 中双击你的**美国 AI 节点**，以常见的 VLESS 节点为例对照以下字段：

| v2rayN 界面字段 | 对应 mihomo 字段 | 说明 |
| :--- | :--- | :--- |
| 地址 (address) | `server` | 节点域名或 IP |
| 端口 (port) | `port` | 服务端监听端口 |
| 用户 ID (id) | `uuid` | UUID 字符串 |
| 传输协议 (network) | `network` | 常见为 `tcp`、`grpc` 或 `ws`（按实际补充 `grpc-opts` 或 `ws-opts`） |
| 流控 (flow) | `flow` | TCP Reality 常见为 `xtls-rprx-vision`（若 v2rayN 为空或非 TCP 则不写此行） |
| SNI / 伪装域名 | `servername` | TLS / Reality 握手域名 |
| 指纹 (fingerprint) | `client-fingerprint` | 填 `chrome`（按节点单独配置，不要写全局 `global-client-fingerprint`） |
| Reality PublicKey / ShortId | `reality-opts.public-key` / `short-id` | 仅 Reality 节点需要；普通 TLS 节点不写 `reality-opts` |
| gRPC serviceName | `grpc-opts.grpc-service-name` | 仅 `network: grpc` 时需要，建议加双引号；服务端留空时显式填 `"GunService"` |

按你的实际协议选择对应模板写入 `/etc/mihomo/nodes.d/01-us-main.yaml`（替换 `YOUR_...` 占位符）：

* **模板 A：VLESS + gRPC + TLS**
  ```bash
  sudo tee /etc/mihomo/nodes.d/01-us-main.yaml >/dev/null << 'EOF'
  name: US-LA-Main
  type: vless
  server: YOUR_US_SERVER_HOST
  port: 443
  uuid: YOUR_UUID
  network: grpc
  tls: true
  udp: true
  servername: YOUR_SNI
  client-fingerprint: chrome
  grpc-opts:
    grpc-service-name: "YOUR_GRPC_SERVICE"
  EOF
  ```

* **模板 B：VLESS + TCP + Reality**
  ```yaml
  name: US-LA-Reality
  type: vless
  server: YOUR_US_SERVER_HOST
  port: 443
  uuid: YOUR_UUID
  network: tcp
  tls: true
  udp: true
  flow: xtls-rprx-vision
  servername: YOUR_SNI
  client-fingerprint: chrome
  reality-opts:
    public-key: YOUR_PUBLIC_KEY
    short-id: YOUR_SHORT_ID
  ```

* **模板 C：其他协议/其他地区节点（如日本 Hysteria2 备用节点 `/etc/mihomo/nodes.d/02-jp-tokyo-hy2.yaml`）**
  ```yaml
  name: JP-Tokyo-HY2
  type: hysteria2
  server: YOUR_HY2_SERVER
  port: 443
  password: YOUR_PASSWORD
  sni: YOUR_HY2_SNI
  ```

#### 3. 编写主配置 `/etc/mihomo/config.yaml`（与节点完全解耦）
执行以下命令生成随机控制器 API 密钥并写入 `/etc/mihomo/config.yaml`：
* `listeners` 的 `local-http` 入站**不直接绑定 `proxy:`**，而是交由 `rules:` 按顺序匹配，从而保证 `localhost`/私网地址与国内镜像站优先命中 `DIRECT`，其余 `20809` 流量再统一命中 `IN-NAME,local-http,PROXY`。
* `tun.mtu` 显式设为 `1400`，避免默认 9000 巨型帧在 WSL2 虚拟网卡中卡顿或断流。
* `dns.listen` 仅绑定 `127.0.0.1:1053`，控制器 API 强制启用随机 `secret`。

```bash
API_SECRET="$(openssl rand -hex 24)"
echo "已生成 mihomo 控制器密钥（请妥善保存）: ${API_SECRET}"

sudo tee /etc/mihomo/config.yaml >/dev/null << EOF
mode: rule
log-level: warning
ipv6: false
find-process-mode: always
external-controller: 127.0.0.1:29090
secret: "${API_SECRET}"

profile:
  store-selected: true
  store-fake-ip: true

listeners:
  # 本机通用 HTTP 代理入站端口（供 CLI 垫片、IDE、桌面应用等使用，交由下方 rules 精细分流）
  - name: local-http
    type: http
    port: 20809
    listen: 127.0.0.1

tun:
  enable: true
  stack: mixed
  device: utun-wsl
  mtu: 1400
  auto-route: true
  auto-detect-interface: true
  strict-route: true
  # RFC 1918 私网流量直接走内核 eth0 绕过 utun-wsl，保留 198.18.0.0/15 Fake-IP 池走 TUN
  route-exclude-address:
    - 10.0.0.0/8
    - 172.16.0.0/12
    - 192.168.0.0/16
  dns-hijack:
    - any:53
    - tcp://any:53

dns:
  enable: true
  ipv6: false
  listen: 127.0.0.1:1053
  enhanced-mode: fake-ip
  fake-ip-range: 198.18.0.1/16
  use-hosts: true
  use-system-hosts: true
  fake-ip-filter:
    - "localhost"
    - "*.local"
    - "+.lan"
    - "time.*"
    - "ntp.*"
  default-nameserver:
    - 223.5.5.5
    - 119.29.29.29
  proxy-server-nameserver:
    - 223.5.5.5
    - 119.29.29.29
  direct-nameserver:
    - 223.5.5.5
    - 119.29.29.29
  nameserver:
    - https://1.1.1.1/dns-query#PROXY
    - https://8.8.8.8/dns-query#PROXY

proxy-providers:
  local-nodes:
    type: file
    path: ./nodes.yaml
    health-check:
      enable: false

proxy-groups:
  - name: PROXY
    type: select
    use:
      - local-nodes

rules:
  # 1. 本地回环与局域网直连（确保 CLI OAuth 本地回调与本地开发服务畅通）
  - DOMAIN,localhost,DIRECT
  - IP-CIDR,127.0.0.0/8,DIRECT,no-resolve
  - IP-CIDR,10.0.0.0/8,DIRECT,no-resolve
  - IP-CIDR,172.16.0.0/12,DIRECT,no-resolve
  - IP-CIDR,192.168.0.0/16,DIRECT,no-resolve

  # 2. 拦截 UDP 443 (QUIC)，强制回落 TCP TLS，防止代理链路不稳定或回退泄漏
  - AND,((NETWORK,UDP),(DST-PORT,443)),REJECT

  # 3. WSL Linux Chrome 及需要走代理的独立 GUI/二进制进程
  - PROCESS-NAME,chrome,PROXY
  - PROCESS-PATH-REGEX,^/opt/google/chrome/.*,PROXY

  # 4. 国内镜像站直连（防止 CLI 子进程执行包安装时消耗美国节点流量）
  - DOMAIN-SUFFIX,mirrors.tuna.tsinghua.edu.cn,DIRECT
  - DOMAIN-SUFFIX,mirrors.aliyun.com,DIRECT
  - DOMAIN-SUFFIX,mirrors.ustc.edu.cn,DIRECT
  - DOMAIN-SUFFIX,npmmirror.com,DIRECT

  # 5. 本机通用 HTTP 入站（所有指向 127.0.0.1:20809 的 CLI 垫片、mihomo-run 与其他本地应用）+ 四大 AI 域名兜底
  - IN-NAME,local-http,PROXY
  - DOMAIN-SUFFIX,openai.com,PROXY
  - DOMAIN-SUFFIX,chatgpt.com,PROXY
  - DOMAIN-SUFFIX,oaistatic.com,PROXY
  - DOMAIN-SUFFIX,oaiusercontent.com,PROXY
  - DOMAIN-SUFFIX,anthropic.com,PROXY
  - DOMAIN-SUFFIX,claude.ai,PROXY
  - DOMAIN-SUFFIX,claude.com,PROXY
  - DOMAIN-SUFFIX,x.ai,PROXY
  - DOMAIN-SUFFIX,grok.com,PROXY
  - DOMAIN-SUFFIX,gemini.google.com,PROXY
  - DOMAIN-SUFFIX,aistudio.google.com,PROXY
  - DOMAIN-SUFFIX,generativelanguage.googleapis.com,PROXY
  - DOMAIN-SUFFIX,cloudcode-pa.googleapis.com,PROXY
  - DOMAIN-SUFFIX,antigravity.google,PROXY
  - DOMAIN-SUFFIX,labs.google,PROXY

  # 6. 其余所有流量走 Win11 物理网卡直连（不消耗海外专线节点，也不经过 Win11 v2rayN）
  - MATCH,DIRECT
EOF

# 设置目录 setgid 与安全权限（root 可写，当前用户组只读，便于 wsl-mihomo-doctor 校验）
sudo chown -R root:"$(id -gn)" /etc/mihomo
sudo chmod 2750 /etc/mihomo /etc/mihomo/nodes.d
sudo chmod 0640 /etc/mihomo/config.yaml /etc/mihomo/nodes.d/*.yaml
```

#### 4. 首次聚合校验并注册 `systemd` 开机自启
`ExecStartPre` 会在每次启动/重启服务前自动重新聚合 `nodes.d/*.yaml` 并执行 `mihomo -t` 语法预检；若新加节点语法有误，会在启动前直接拦截报错：

```bash
# 先手动试跑聚合 + 语法检查（看到 test is successful 即可继续）
sudo /usr/local/bin/mihomo-build-nodes /etc/mihomo/nodes.d /etc/mihomo/nodes.yaml
sudo /usr/local/bin/mihomo -t -d /etc/mihomo

# 注册 systemd 服务
sudo tee /etc/systemd/system/mihomo.service >/dev/null << 'EOF'
[Unit]
Description=mihomo Proxy Daemon (WSL2 Isolated Proxy)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStartPre=/usr/local/bin/mihomo-build-nodes /etc/mihomo/nodes.d /etc/mihomo/nodes.yaml
ExecStartPre=/usr/local/bin/mihomo -t -d /etc/mihomo
ExecStart=/usr/local/bin/mihomo -d /etc/mihomo
Restart=on-failure
RestartSec=3s
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable --now mihomo
```

* **本步验证**：
  ```bash
  sudo systemctl status mihomo --no-pager
  ip addr show utun-wsl
  ss -tln | grep -E '20809|29090'
  ```
  确认服务状态为 `active (running)`，`utun-wsl` 网卡已启动且 `MTU 1400`，`127.0.0.1:20809` 与 `127.0.0.1:29090` 正常监听。

---

### 第 7 步：配置隔离式 CLI 垫片（`~/.local/mihomo-shims`）、双 Shell 持久化与 `git` 独立北京时间

> **为什么使用垫片目录而非 Shell `alias`**：`alias` 仅在交互式 Shell 中生效，且无法跨 Zsh/Bash 或 IDE 子进程统一工作；而将垫片隔离在 `~/.local/mihomo-shims`（并排在 `PATH` 最前），既不会覆盖 `~/.local/bin` 中的原生 CLI 二进制，又能在所有终端与子进程中统一生效并实现 **fail-closed 端口熔断**（代理挂掉直接拒绝启动，绝不回落直连暴露真实 IP）。

#### 1. 安装全局 fail-closed 代理执行器 `/usr/local/bin/mihomo-run`
仅注入 `HTTP_PROXY` / `HTTPS_PROXY` / `NO_PROXY`（不设置 `ALL_PROXY`，避免部分 CLI 的 SOCKS 兼容异常）：

```bash
sudo tee /usr/local/bin/mihomo-run >/dev/null << 'EOF'
#!/usr/bin/env bash
set -euo pipefail

PROXY_HOST="${MIHOMO_PROXY_HOST:-127.0.0.1}"
PROXY_PORT="${MIHOMO_PROXY_PORT:-20809}"
PROXY_URL="http://${PROXY_HOST}:${PROXY_PORT}"
SHIM_DIR="${SHIM_DIR:-$HOME/.local/mihomo-shims}"

if [[ $# -lt 1 ]]; then
  echo "Usage: mihomo-run <command> [args...]" >&2
  exit 2
fi

# Fail-closed check: refuse to launch if mihomo HTTP proxy port is down
if ! nc -z -w 2 "$PROXY_HOST" "$PROXY_PORT" >/dev/null 2>&1; then
  echo "[mihomo-run] ERROR: Proxy ${PROXY_URL} is unreachable! Refusing to run '$1' (fail-closed)." >&2
  echo "[mihomo-run] Check: sudo systemctl status mihomo" >&2
  exit 1
fi

# Strip SHIM_DIR from PATH to locate the real binary and prevent recursion
CLEAN_PATH="$(printf '%s' "$PATH" | awk -v RS=':' -v ORS=':' -v d="${SHIM_DIR%/}" -v d2="${SHIM_DIR%/}/" '$0 != "" && $0 != d && $0 != d2 { print }' | sed 's/:$//')"
CMD="$1"
shift

REAL_BIN="$(PATH="$CLEAN_PATH" command -v "$CMD" || true)"
if [[ -z "$REAL_BIN" ]]; then
  echo "[mihomo-run] ERROR: Real binary for '${CMD}' not found in PATH." >&2
  exit 127
fi

export HTTP_PROXY="$PROXY_URL"
export HTTPS_PROXY="$PROXY_URL"
export http_proxy="$PROXY_URL"
export https_proxy="$PROXY_URL"
export NO_PROXY="localhost,127.0.0.1,::1"
export no_proxy="localhost,127.0.0.1,::1"
unset ALL_PROXY all_proxy

# Keep original PATH so child shells/tools retain ~/.local/mihomo-shims;
# exec uses the resolved absolute REAL_BIN path so it cannot recurse.
exec "$REAL_BIN" "$@"
EOF
sudo chmod 0755 /usr/local/bin/mihomo-run
```

#### 2. 在 `~/.local/mihomo-shims` 中生成 4 个 AI CLI 垫片
```bash
mkdir -p "$HOME/.local/mihomo-shims"

for cli in claude codex agy grok; do
  cat > "$HOME/.local/mihomo-shims/${cli}" << EOF
#!/usr/bin/env bash
exec /usr/local/bin/mihomo-run ${cli} "\$@"
EOF
  chmod 0755 "$HOME/.local/mihomo-shims/${cli}"
done
```

#### 3. 单独封装 `git` 使用北京时间（`~/.local/bin/git`）
因为 `PATH` 优先级为 `~/.local/mihomo-shims` → `~/.local/bin` → `/usr/bin`，在 `~/.local/bin/git` 放置轻量包装脚本，仅在 `git` 进程内部注入 `TZ="Asia/Shanghai"`。所有 `git commit` 与 `git log`（包括 AI CLI 自动调用 `git` 时）均自动记录 `+0800` 北京时间，而系统、Chrome 与 AI 工具本身依然严格保持美国时区：

```bash
mkdir -p "$HOME/.local/bin"
cat > "$HOME/.local/bin/git" << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
SELF_DIR="$HOME/.local/bin"
CLEAN_PATH="$(printf '%s' "$PATH" | awk -v RS=':' -v ORS=':' -v d="$SELF_DIR" -v d2="${SELF_DIR}/" '$0 != "" && $0 != d && $0 != d2 { print }' | sed 's/:$//')"
REAL_GIT="$(PATH="$CLEAN_PATH" command -v git)"
exec env TZ="Asia/Shanghai" "$REAL_GIT" "$@"
EOF
chmod 0755 "$HOME/.local/bin/git"
```

#### 4. 双 Shell 持久化（同时配置 `~/.zshrc` 与 `~/.bashrc`）
将美国时区（按你的实际节点城市调整）、Linux Chrome 默认浏览器与 `PATH` 顺序写入两个 Shell 配置文件：

```bash
(
  set -euo pipefail
  TARGET_TZ="America/Los_Angeles"

  upsert_rc_block() {
    local rc_file="$1"
    local is_zsh="$2"
    local tmp_file
    touch "$rc_file"
    tmp_file="$(mktemp)"
    awk '
      /^# >>> wsl-mihomo-env >>>$/ { skip = 1; next }
      /^# <<< wsl-mihomo-env <<<$/ { skip = 0; next }
      !skip { print }
    ' "$rc_file" > "$tmp_file"
    {
      echo ""
      echo "# >>> wsl-mihomo-env >>>"
      [[ "$is_zsh" == "1" ]] && echo "typeset -U path PATH"
      echo 'export PATH="$HOME/.local/mihomo-shims:$HOME/.local/bin:$PATH"'
      echo 'export BROWSER="/usr/bin/google-chrome"'
      echo "export TZ=\"${TARGET_TZ}\""
      echo "# <<< wsl-mihomo-env <<<"
    } >> "$tmp_file"
    mv "$tmp_file" "$rc_file"
  }

  upsert_rc_block "$HOME/.zshrc" 1
  upsert_rc_block "$HOME/.bashrc" 0
)

# 重载当前登录 Shell
exec "$SHELL" -l
```

#### 5. （可选）Claude Code 官方设置兜底
若某工具会绕过 `PATH` 直接按绝对路径调用 `claude`，可在 `~/.claude/settings.json` 中同步写入代理环境（如文件已存在，请合并 `"env"` 字段）：
```json
{
  "env": {
    "HTTP_PROXY": "http://127.0.0.1:20809",
    "HTTPS_PROXY": "http://127.0.0.1:20809",
    "NO_PROXY": "localhost,127.0.0.1,::1"
  }
}
```

* **本步验证**：
  ```bash
  which claude codex agy grok git
  date
  git log -1 --format="%ai %ad" 2>/dev/null || echo "在任意 Git 仓库中可执行此行验证 +0800"
  ```
  确认 4 个 AI CLI 指向 `~/.local/mihomo-shims/<cli>`，`git` 指向 `~/.local/bin/git`，`date` 显示美国当地时间，而 `git` 日志/提交时间显示 `+0800`。

---

### 第 8 步（可选）：部署按节点持久化流量统计与实时连接汇总（`mihomo-trafficd` / `mihomo-traffic`）

`mihomo` 内核自带的全局流量统计包含 `DIRECT` 直连且重启清零。通过本步部署零第三方依赖的 Python 3 后台采集服务 **`mihomo-trafficd`** 与查询命令 **`mihomo-traffic`**，可自动剔除 `DIRECT` / `REJECT`，按**节点、日期、月份及进程**持久化落盘（默认按北京时间 `Asia/Shanghai` 切分账期，不受 Shell 美西 `TZ` 影响），并支持一条命令查看当前全部活跃连接。

#### 1. 安装后台采集守护进程 `/usr/local/bin/mihomo-trafficd`
```bash
sudo tee /usr/local/bin/mihomo-trafficd >/dev/null << 'EOF'
#!/usr/bin/env python3
"""Lightweight per-node persistent traffic collector for mihomo (Python 3 stdlib only)."""
import datetime
import http.client
import json
import os
import re
import signal
import sys
import threading
import time

try:
    from zoneinfo import ZoneInfo
except ImportError:
    ZoneInfo = None

CONFIG_PATH = os.environ.get("MIHOMO_CONFIG", "/etc/mihomo/config.yaml")
CTRL_HOST = os.environ.get("MIHOMO_CTRL_HOST", "127.0.0.1")
CTRL_PORT = int(os.environ.get("MIHOMO_CTRL_PORT", "29090"))
STATE_FILE = os.environ.get("MIHOMO_TRAFFIC_FILE", "/var/lib/mihomo-traffic/stats.json")
TRAFFIC_TZ_NAME = os.environ.get("MIHOMO_TRAFFIC_TZ", "Asia/Shanghai")
POLL_INTERVAL = max(0.2, float(os.environ.get("MIHOMO_POLL_INTERVAL", "1.0")))
FLUSH_INTERVAL = max(1.0, float(os.environ.get("MIHOMO_FLUSH_INTERVAL", "30.0")))
IGNORE_NODES = {"DIRECT", "REJECT", "REJECT-DROP", "PASS", "COMPATIBLE", ""}

running = True
flush_requested = False
wake_event = threading.Event()


def resolve_tz(tz_name):
    if ZoneInfo is not None:
        try:
            return ZoneInfo(tz_name)
        except Exception:
            pass
    if tz_name in ("Asia/Shanghai", "Asia/Chongqing", "Asia/Harbin", "PRC"):
        return datetime.timezone(datetime.timedelta(hours=8))
    return datetime.timezone.utc


def handle_stop(signum, frame):
    global running
    running = False
    wake_event.set()


def handle_flush(signum, frame):
    global flush_requested
    flush_requested = True
    wake_event.set()


signal.signal(signal.SIGTERM, handle_stop)
signal.signal(signal.SIGINT, handle_stop)
if hasattr(signal, "SIGUSR1"):
    signal.signal(signal.SIGUSR1, handle_flush)


def read_secret(path):
    if not os.path.isfile(path):
        return ""
    try:
        with open(path, encoding="utf-8", errors="ignore") as f:
            for line in f:
                m = re.match(r'^secret:\s*(?:"([^"]*)"|\'([^\']*)\'|([^#\s]*))', line)
                if m:
                    return next((g for g in m.groups() if g is not None), "")
    except OSError as e:
        sys.stderr.write(f"[mihomo-trafficd] WARN: cannot read {path}: {e}\n")
    return ""


def empty_state(tz_name):
    return {
        "tz": tz_name,
        "total": {},
        "monthly": {},
        "daily": {},
        "process_total": {},
        "process_monthly": {},
        "process_daily": {},
    }


def load_state(path, tz_name):
    if not os.path.isfile(path):
        return empty_state(tz_name), False
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
        if not isinstance(data, dict):
            raise ValueError("root JSON is not an object")
        had_pd = isinstance(data.get("process_daily"), dict)
        had_pt = isinstance(data.get("process_total"), dict)
        for k in ("total", "monthly", "daily", "process_total", "process_monthly", "process_daily"):
            if not isinstance(data.get(k), dict):
                data[k] = {}
        data["process_monthly"], mig_m = normalize_process_periods(data["process_monthly"])
        data["process_daily"], mig_d = normalize_process_periods(data["process_daily"])
        data["process_total"], mig_t = normalize_process_bucket(data["process_total"])
        backfilled_pt = False
        if (not had_pt or not data["process_total"]) and data["process_monthly"]:
            for mb in data["process_monthly"].values():
                for k, v in mb.items():
                    add_bytes(data["process_total"], k, int(v.get("up", 0)), int(v.get("down", 0)))
            backfilled_pt = bool(data["process_total"])
        data["tz"] = tz_name
        return data, (mig_m or mig_d or mig_t or backfilled_pt or (not had_pd) or (not had_pt))
    except Exception as e:
        backup = f"{path}.corrupt.{int(time.time())}"
        try:
            os.replace(path, backup)
            sys.stderr.write(f"[mihomo-trafficd] WARN: corrupt state backed up to {backup}: {e}\n")
        except OSError:
            sys.stderr.write(f"[mihomo-trafficd] WARN: failed to load {path}: {e}\n")
        return empty_state(tz_name), False


def save_state(path, state):
    abs_path = os.path.abspath(path)
    state_dir = os.path.dirname(abs_path)
    os.makedirs(state_dir, mode=0o755, exist_ok=True)
    tmp = f"{abs_path}.tmp"
    with open(tmp, "w", encoding="utf-8", newline="\n") as f:
        json.dump(state, f, ensure_ascii=False, indent=2)
        f.write("\n")
        f.flush()
        os.fsync(f.fileno())
    os.chmod(tmp, 0o644)
    os.replace(tmp, abs_path)


def add_bytes(bucket, key, up, down):
    rec = bucket.setdefault(key, {"up": 0, "down": 0})
    rec["up"] = int(rec.get("up", 0)) + up
    rec["down"] = int(rec.get("down", 0)) + down


SEMVER_BIN_RE = re.compile(r"^\d+\.\d+\.\d+(?:[-+][A-Za-z0-9._-]+)?$")
AGY_OLD_BIN_RE = re.compile(r"^agy(?:\.\d+\.old)?(?:\s+\(deleted\))?$")


def canonicalize_proc_name(proc, proc_path=""):
    p = (proc_path or "").strip().replace("\\", "/")
    base = (proc or "").strip() or (os.path.basename(p) if p else "")

    if p:
        if "/.local/share/claude/" in p or "/.claude/" in p:
            return "claude"
        if "/.grok/" in p:
            return "grok"
        if "/.vscode-server/" in p or "/.vscode-remote-containers/" in p:
            return "vscode-server"
        if "/.qoder-cn/" in p:
            return "qoderclicn"
        if "/.qoder/" in p:
            return "qodercli"
        if "/@openai/codex" in p or "/codex-linux-" in p:
            return "codex"
        if "/git-core/git-" in p:
            return "git"
        if p.startswith("/opt/google/chrome/"):
            return "chrome"

    if base:
        if SEMVER_BIN_RE.match(base):
            return "claude"
        if AGY_OLD_BIN_RE.match(base):
            return "agy"
        if base == "agent-host" or base.startswith("agent-host-"):
            return "grok"
        if base.startswith("qoderclicn-"):
            return "qoderclicn"
        if base.startswith("qodercli-"):
            return "qodercli"
        if base.startswith("git-remote-") or base in ("git-http-fetch", "git-http-push"):
            return "git"
        return base

    return ""


def extract_proc_label(meta):
    label = canonicalize_proc_name(meta.get("process"), meta.get("processPath"))
    if label:
        return label
    inbound = (meta.get("inboundName") or "").strip()
    return inbound or "unknown"


def normalize_process_bucket(bucket):
    migrated = False
    if not isinstance(bucket, dict):
        return {}, True
    new_bucket = {}
    for key, val in bucket.items():
        if not isinstance(val, dict):
            migrated = True
            continue
        u = int(val.get("up", 0))
        d = int(val.get("down", 0))
        if ":" in key:
            node, raw_proc = key.rsplit(":", 1)
            canon = canonicalize_proc_name(raw_proc) or raw_proc or "unknown"
            new_key = f"{node}:{canon}"
        else:
            new_key = canonicalize_proc_name(key) or key or "unknown"
        if new_key != key or new_key in new_bucket:
            migrated = True
        add_bytes(new_bucket, new_key, u, d)
    return new_bucket, migrated


def normalize_process_periods(periods):
    migrated = False
    if not isinstance(periods, dict):
        return {}, True
    out = {}
    for period_key, bucket in periods.items():
        new_bucket, mig = normalize_process_bucket(bucket)
        if mig:
            migrated = True
        out[period_key] = new_bucket
    return out, migrated


def close_conn(conn):
    if conn is not None:
        try:
            conn.close()
        except Exception:
            pass
    return None


def main():
    global flush_requested
    tz = resolve_tz(TRAFFIC_TZ_NAME)
    state, migrated = load_state(STATE_FILE, TRAFFIC_TZ_NAME)
    if migrated or not os.path.exists(STATE_FILE):
        save_state(STATE_FILE, state)

    seen = {}  # proxy conn_id -> (last_up, last_down)
    last_flush = time.monotonic()
    last_err_log = 0.0
    dirty = False
    secret = read_secret(CONFIG_PATH)
    headers = {"Authorization": f"Bearer {secret}"} if secret else {}
    conn = None

    while running:
        wake_event.clear()
        try:
            if conn is None:
                conn = http.client.HTTPConnection(CTRL_HOST, CTRL_PORT, timeout=3)
            conn.request("GET", "/connections", headers=headers)
            resp = conn.getresponse()
            body = resp.read()

            if resp.status == 401:
                secret = read_secret(CONFIG_PATH)
                headers = {"Authorization": f"Bearer {secret}"} if secret else {}
                conn = close_conn(conn)
                wake_event.wait(2.0)
                continue
            if resp.status != 200:
                conn = close_conn(conn)
                now_mono = time.monotonic()
                if now_mono - last_err_log >= 60.0:
                    sys.stderr.write(f"[mihomo-trafficd] WARN: /connections returned HTTP {resp.status}\n")
                    last_err_log = now_mono
                wake_event.wait(2.0)
                continue

            data = json.loads(body)
            conns = data.get("connections") or []
            now = datetime.datetime.now(tz)
            month_key = now.strftime("%Y-%m")
            day_key = now.strftime("%Y-%m-%d")
            active_proxy_ids = set()

            for c in conns:
                cid = c.get("id")
                if not cid:
                    continue
                chains = c.get("chains") or []
                node = chains[0] if chains else ""
                if node in IGNORE_NODES:
                    continue

                active_proxy_ids.add(cid)
                cur_up = max(0, int(c.get("upload") or 0))
                cur_down = max(0, int(c.get("download") or 0))
                prev_up, prev_down = seen.get(cid, (0, 0))
                du = max(0, cur_up - prev_up)
                dd = max(0, cur_down - prev_down)
                seen[cid] = (cur_up, cur_down)

                if du or dd:
                    add_bytes(state["total"], node, du, dd)
                    add_bytes(state["monthly"].setdefault(month_key, {}), node, du, dd)
                    add_bytes(state["daily"].setdefault(day_key, {}), node, du, dd)
                    proc = extract_proc_label(c.get("metadata") or {})
                    proc_key = f"{node}:{proc}"
                    add_bytes(state["process_total"], proc_key, du, dd)
                    add_bytes(state["process_monthly"].setdefault(month_key, {}), proc_key, du, dd)
                    add_bytes(state["process_daily"].setdefault(day_key, {}), proc_key, du, dd)
                    dirty = True

            if len(seen) != len(active_proxy_ids):
                for cid in list(seen.keys()):
                    if cid not in active_proxy_ids:
                        del seen[cid]

        except Exception as e:
            conn = close_conn(conn)
            now_mono = time.monotonic()
            if running and (now_mono - last_err_log >= 60.0):
                sys.stderr.write(f"[mihomo-trafficd] WARN: poll error ({e}); retrying...\n")
                last_err_log = now_mono
            if flush_requested:
                try:
                    save_state(STATE_FILE, state)
                    last_flush = now_mono
                    dirty = False
                except Exception as se:
                    sys.stderr.write(f"[mihomo-trafficd] ERROR: flush failed: {se}\n")
                flush_requested = False
            wake_event.wait(2.0)
            continue

        now_mono = time.monotonic()
        if flush_requested or (dirty and (now_mono - last_flush >= FLUSH_INTERVAL)):
            try:
                save_state(STATE_FILE, state)
                last_flush = now_mono
                dirty = False
            except Exception as se:
                sys.stderr.write(f"[mihomo-trafficd] ERROR: save_state failed: {se}\n")
            flush_requested = False

        wake_event.wait(POLL_INTERVAL)

    conn = close_conn(conn)
    if dirty or not os.path.exists(STATE_FILE):
        try:
            save_state(STATE_FILE, state)
        except Exception as se:
            sys.stderr.write(f"[mihomo-trafficd] ERROR: final save failed: {se}\n")


if __name__ == "__main__":
    main()
EOF
sudo chmod 0755 /usr/local/bin/mihomo-trafficd
```

#### 2. 安装查询与实时连接汇总命令 `/usr/local/bin/mihomo-traffic`
```bash
sudo tee /usr/local/bin/mihomo-traffic >/dev/null << 'EOF'
#!/usr/bin/env python3
"""Display persistent per-node stats and live active connections for mihomo (Python 3 stdlib only)."""
import datetime
import http.client
import json
import os
import re
import sys
import unicodedata
from collections import defaultdict

try:
    from zoneinfo import ZoneInfo
except ImportError:
    ZoneInfo = None

CONFIG_PATH = os.environ.get("MIHOMO_CONFIG", "/etc/mihomo/config.yaml")
CTRL_HOST = os.environ.get("MIHOMO_CTRL_HOST", "127.0.0.1")
CTRL_PORT = int(os.environ.get("MIHOMO_CTRL_PORT", "29090"))
STATE_FILE = os.environ.get("MIHOMO_TRAFFIC_FILE", "/var/lib/mihomo-traffic/stats.json")
DEFAULT_TZ = os.environ.get("MIHOMO_TRAFFIC_TZ", "Asia/Shanghai")
NON_PROXY_NODES = {"DIRECT", "REJECT", "REJECT-DROP", "PASS", "COMPATIBLE", ""}
SEMVER_BIN_RE = re.compile(r"^\d+\.\d+\.\d+(?:[-+][A-Za-z0-9._-]+)?$")
AGY_OLD_BIN_RE = re.compile(r"^agy(?:\.\d+\.old)?(?:\s+\(deleted\))?$")
PROC_DISPLAY_ALIASES = {
    "node": "npm/nodejs",
}


def canonicalize_proc_name(proc, proc_path=""):
    p = (proc_path or "").strip().replace("\\", "/")
    base = (proc or "").strip() or (os.path.basename(p) if p else "")

    if p:
        if "/.local/share/claude/" in p or "/.claude/" in p:
            return "claude"
        if "/.grok/" in p:
            return "grok"
        if "/.vscode-server/" in p or "/.vscode-remote-containers/" in p:
            return "vscode-server"
        if "/.qoder-cn/" in p:
            return "qoderclicn"
        if "/.qoder/" in p:
            return "qodercli"
        if "/@openai/codex" in p or "/codex-linux-" in p:
            return "codex"
        if "/git-core/git-" in p:
            return "git"
        if p.startswith("/opt/google/chrome/"):
            return "chrome"

    if base:
        if SEMVER_BIN_RE.match(base):
            return "claude"
        if AGY_OLD_BIN_RE.match(base):
            return "agy"
        if base == "agent-host" or base.startswith("agent-host-"):
            return "grok"
        if base.startswith("qoderclicn-"):
            return "qoderclicn"
        if base.startswith("qodercli-"):
            return "qodercli"
        if base.startswith("git-remote-") or base in ("git-http-fetch", "git-http-push"):
            return "git"
        return base

    return ""


def extract_proc_label(meta):
    label = canonicalize_proc_name(meta.get("process"), meta.get("processPath"))
    if label:
        return label
    inbound = (meta.get("inboundName") or "").strip()
    return inbound or "unknown"


def format_proc_display(proc, proc_path=""):
    canon = canonicalize_proc_name(proc, proc_path) or "unknown"
    return PROC_DISPLAY_ALIASES.get(canon, canon)


def format_process_bucket(bucket):
    merged = {}
    for key, val in (bucket or {}).items():
        if not isinstance(val, dict):
            continue
        u = int(val.get("up", 0))
        d = int(val.get("down", 0))
        if ":" in key:
            node, raw_proc = key.rsplit(":", 1)
            disp_key = f"{node}:{format_proc_display(raw_proc)}"
        else:
            disp_key = format_proc_display(key)
        rec = merged.setdefault(disp_key, {"up": 0, "down": 0})
        rec["up"] += u
        rec["down"] += d
    return merged


def resolve_tz(tz_name):
    if ZoneInfo is not None:
        try:
            return ZoneInfo(tz_name)
        except Exception:
            pass
    if tz_name in ("Asia/Shanghai", "Asia/Chongqing", "Asia/Harbin", "PRC"):
        return datetime.timezone(datetime.timedelta(hours=8))
    return datetime.timezone.utc


def disp_width(text):
    w = 0
    for ch in text:
        w += 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1
    return w


def pad_left(text, width):
    return text + " " * max(0, width - disp_width(text))


def pad_right(text, width):
    return " " * max(0, width - disp_width(text)) + text


def fmt(b):
    val = float(b)
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if val < 1024.0 or unit == "TB":
            return f"{val:.2f} {unit}" if unit != "B" else f"{int(val)} B"
        val /= 1024.0


def read_secret(path):
    if not os.path.isfile(path):
        return ""
    try:
        with open(path, encoding="utf-8", errors="ignore") as f:
            for line in f:
                m = re.match(r'^secret:\s*(?:"([^"]*)"|\'([^\']*)\'|([^#\s]*))', line)
                if m:
                    return next((g for g in m.groups() if g is not None), "")
    except PermissionError:
        return ""
    return ""


def print_usage():
    print(
        "用法: mihomo-traffic [范围] [-v|--verbose]\n"
        "  mihomo-traffic                 查看今日各节点代理流量\n"
        "  mihomo-traffic YYYY-MM-DD      查看指定日期各节点代理流量 (如 2026-12-26)\n"
        "  mihomo-traffic YYYY-MM         查看指定月份各节点代理流量 (如 2026-12)\n"
        "  mihomo-traffic YYYY            查看指定年份各节点代理流量 (如 2026)\n"
        "  mihomo-traffic total           查看历史累计各节点代理流量\n"
        "  mihomo-traffic live [-v]       查看当前活跃连接\n"
        "  -v, --verbose                  附带按进程明细 (live 下含目标连接明细)\n"
        "  -h, --help                     显示帮助"
    )


def sum_period_buckets(periods, prefix=""):
    merged = {}
    if not isinstance(periods, dict):
        return merged
    for pk, bucket in periods.items():
        if prefix and not str(pk).startswith(prefix):
            continue
        if not isinstance(bucket, dict):
            continue
        for k, v in bucket.items():
            if not isinstance(v, dict):
                continue
            rec = merged.setdefault(k, {"up": 0, "down": 0})
            rec["up"] += int(v.get("up", 0))
            rec["down"] += int(v.get("down", 0))
    return merged


def parse_conn_age(start_str, now_utc):
    s = (start_str or "").strip()
    if not s:
        return None
    try:
        if s.endswith("Z"):
            s = s[:-1] + "+00:00"
        s = re.sub(r"\.(\d{6})\d+", r".\1", s)
        dt = datetime.datetime.fromisoformat(s)
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=datetime.timezone.utc)
        return max(0.0, (now_utc - dt.astimezone(datetime.timezone.utc)).total_seconds())
    except Exception:
        return None


def fmt_age(sec):
    if sec is None:
        return "-"
    total_s = max(0, int(sec))
    if total_s < 60:
        return f"{total_s}s"
    if total_s < 3600:
        m, s = divmod(total_s, 60)
        return f"{m}m{s:02d}s"
    if total_s < 86400:
        h, rem = divmod(total_s, 3600)
        return f"{h}h{rem // 60:02d}m"
    d, rem = divmod(total_s, 86400)
    return f"{d}d{rem // 3600:02d}h"


def print_table(title, bucket):
    print(f"\n=== {title} ===")
    if not bucket:
        print("  (暂无记录)")
        return
    name_w = max(26, max(disp_width(k) for k in bucket) + 2)
    header = (
        f"  {pad_left('名称', name_w)} "
        f"{pad_right('上传', 12)} "
        f"{pad_right('下载', 12)} "
        f"{pad_right('合计', 12)}"
    )
    sep = "  " + "-" * (name_w + 1 + 12 + 1 + 12 + 1 + 12)
    print(header)
    print(sep)
    tot_u = tot_d = 0
    for k, v in sorted(bucket.items(), key=lambda x: x[1].get("up", 0) + x[1].get("down", 0), reverse=True):
        u = int(v.get("up", 0))
        d = int(v.get("down", 0))
        tot_u += u
        tot_d += d
        print(f"  {pad_left(k, name_w)} {pad_right(fmt(u), 12)} {pad_right(fmt(d), 12)} {pad_right(fmt(u + d), 12)}")
    print(sep)
    print(f"  {pad_left('TOTAL', name_w)} {pad_right(fmt(tot_u), 12)} {pad_right(fmt(tot_d), 12)} {pad_right(fmt(tot_u + tot_d), 12)}")


def show_live(detail=False):
    secret = read_secret(CONFIG_PATH)
    headers = {"Authorization": f"Bearer {secret}"} if secret else {}
    conn = None
    try:
        conn = http.client.HTTPConnection(CTRL_HOST, CTRL_PORT, timeout=3)
        conn.request("GET", "/connections", headers=headers)
        resp = conn.getresponse()
        body = resp.read()
    except Exception as e:
        print(f"无法连接 mihomo 控制器 ({CTRL_HOST}:{CTRL_PORT}): {e}", file=sys.stderr)
        sys.exit(1)
    finally:
        if conn is not None:
            try:
                conn.close()
            except Exception:
                pass

    if resp.status == 401:
        print(f"控制器鉴权失败 (HTTP 401)：请确认当前用户可读取 {CONFIG_PATH} 中的 secret", file=sys.stderr)
        sys.exit(1)
    if resp.status != 200:
        print(f"控制器返回异常状态: HTTP {resp.status}", file=sys.stderr)
        sys.exit(1)

    data = json.loads(body)
    conns = data.get("connections") or []
    print(f"\n=== 当前活跃连接 · 按节点汇总 (共 {len(conns)} 条) ===")
    if not conns:
        print("  (当前无活跃连接)")
        return

    now_utc = datetime.datetime.now(datetime.timezone.utc)
    agg = defaultdict(lambda: [0, 0, 0])  # node -> [up, down, count]
    node_procs = defaultdict(set)         # node -> {proc}
    proc_agg = defaultdict(lambda: [0, 0, 0])  # (node, proc) -> [up, down, count]
    target_agg = defaultdict(lambda: defaultdict(lambda: [0, 0, 0, None]))  # node -> (proc, target) -> [up, down, cnt, max_age]

    for c in conns:
        chains = c.get("chains") or ["UNKNOWN"]
        node = chains[0]
        u = int(c.get("upload") or 0)
        d = int(c.get("download") or 0)
        meta = c.get("metadata") or {}
        proc = format_proc_display(extract_proc_label(meta))

        agg[node][0] += u
        agg[node][1] += d
        agg[node][2] += 1
        node_procs[node].add(proc)

        if detail:
            proc_agg[(node, proc)][0] += u
            proc_agg[(node, proc)][1] += d
            proc_agg[(node, proc)][2] += 1

            host = (meta.get("host") or meta.get("destinationIP") or "?").strip()
            port = str(meta.get("destinationPort") or "").strip()
            if ":" in host and port and not host.startswith("["):
                target = f"[{host}]:{port}"
            else:
                target = f"{host}:{port}" if port else host

            age = parse_conn_age(c.get("start"), now_utc)
            slot = target_agg[node][(proc, target)]
            slot[0] += u
            slot[1] += d
            slot[2] += 1
            if age is not None and (slot[3] is None or age > slot[3]):
                slot[3] = age

    sorted_nodes = sorted(
        agg.keys(),
        key=lambda n: (n in NON_PROXY_NODES, -(agg[n][0] + agg[n][1]), n),
    )

    node_w = max(22, max(disp_width(n) for n in agg) + 2)
    print(
        f"  {pad_left('节点', node_w)} "
        f"{pad_right('连接数', 8)} "
        f"{pad_right('进程数', 8)} "
        f"{pad_right('上传', 12)} "
        f"{pad_right('下载', 12)} "
        f"{pad_right('合计', 12)}"
    )
    sep = "  " + "-" * (node_w + 1 + 8 + 1 + 8 + 1 + 12 + 1 + 12 + 1 + 12)
    print(sep)
    proxy_u = proxy_d = proxy_cnt = 0
    all_u = all_d = all_cnt = 0
    proxy_procs = set()
    all_procs = set()
    for node in sorted_nodes:
        u, d, cnt = agg[node]
        p_set = node_procs[node]
        all_u += u
        all_d += d
        all_cnt += cnt
        all_procs |= p_set
        if node not in NON_PROXY_NODES:
            proxy_u += u
            proxy_d += d
            proxy_cnt += cnt
            proxy_procs |= p_set
        print(
            f"  {pad_left(node, node_w)} "
            f"{pad_right(str(cnt), 8)} "
            f"{pad_right(str(len(p_set)), 8)} "
            f"{pad_right(fmt(u), 12)} "
            f"{pad_right(fmt(d), 12)} "
            f"{pad_right(fmt(u + d), 12)}"
        )
    print(sep)
    print(
        f"  {pad_left('代理节点小计', node_w)} "
        f"{pad_right(str(proxy_cnt), 8)} "
        f"{pad_right(str(len(proxy_procs)), 8)} "
        f"{pad_right(fmt(proxy_u), 12)} "
        f"{pad_right(fmt(proxy_d), 12)} "
        f"{pad_right(fmt(proxy_u + proxy_d), 12)}"
    )
    print(
        f"  {pad_left('全部连接合计', node_w)} "
        f"{pad_right(str(all_cnt), 8)} "
        f"{pad_right(str(len(all_procs)), 8)} "
        f"{pad_right(fmt(all_u), 12)} "
        f"{pad_right(fmt(all_d), 12)} "
        f"{pad_right(fmt(all_u + all_d), 12)}"
    )

    if detail:
        print("\n=== 当前活跃连接 · 按进程汇总 (节点:进程) ===")
        proc_name_w = max(26, max(disp_width(f"{n}:{p}") for (n, p) in proc_agg) + 2)
        print(
            f"  {pad_left('名称', proc_name_w)} "
            f"{pad_right('连接数', 8)} "
            f"{pad_right('上传', 12)} "
            f"{pad_right('下载', 12)} "
            f"{pad_right('合计', 12)}"
        )
        p_sep = "  " + "-" * (proc_name_w + 1 + 8 + 1 + 12 + 1 + 12 + 1 + 12)
        print(p_sep)
        sorted_procs = sorted(
            proc_agg.items(),
            key=lambda kv: (kv[0][0] in NON_PROXY_NODES, -(kv[1][0] + kv[1][1]), kv[0][0], kv[0][1]),
        )
        for (node, proc), (u, d, cnt) in sorted_procs:
            print(
                f"  {pad_left(f'{node}:{proc}', proc_name_w)} "
                f"{pad_right(str(cnt), 8)} "
                f"{pad_right(fmt(u), 12)} "
                f"{pad_right(fmt(d), 12)} "
                f"{pad_right(fmt(u + d), 12)}"
            )

        print("\n=== 当前活跃连接 · 目标明细 (同进程同目标自动合并) ===")
        proc_w = max(14, max((disp_width(p) for n in sorted_nodes for (p, _) in target_agg[n]), default=14) + 2)
        tgt_w = max(32, min(52, max((disp_width(t) for n in sorted_nodes for (_, t) in target_agg[n]), default=32) + 2))
        for idx, node in enumerate(sorted_nodes):
            if idx > 0:
                print()
            print(f"  [{node}]")
            items = sorted(
                target_agg[node].items(),
                key=lambda kv: (-(kv[1][0] + kv[1][1]), -kv[1][2], kv[0][0], kv[0][1]),
            )
            for (proc, target), (u, d, cnt, max_age) in items[:20]:
                t_disp = target if disp_width(target) <= tgt_w - 1 else (target[: tgt_w - 4] + "...")
                print(
                    f"    {pad_left(proc, proc_w)} "
                    f"{pad_left(t_disp, tgt_w)} "
                    f"{pad_right(f'x{cnt}', 4)} "
                    f"{pad_right(fmt_age(max_age), 8)}   "
                    f"↑{pad_right(fmt(u), 10)}   "
                    f"↓{pad_right(fmt(d), 10)}"
                )
            if len(items) > 20:
                print(f"    ... 另有 {len(items) - 20} 个目标已省略")


def show_stats(scope="today", target=None, verbose=False):
    if not os.path.isfile(STATE_FILE):
        print(f"尚未生成统计文件：{STATE_FILE}（请确认 mihomo-trafficd 服务已运行）", file=sys.stderr)
        sys.exit(1)

    try:
        with open(STATE_FILE, encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, json.JSONDecodeError) as e:
        print(f"读取统计文件失败（{STATE_FILE}）: {e}", file=sys.stderr)
        sys.exit(1)

    tz_name = data.get("tz") or DEFAULT_TZ
    now = datetime.datetime.now(resolve_tz(tz_name))

    if scope == "total":
        print_table("历史累计各节点代理流量", data.get("total", {}))
        if verbose:
            proc_total = data.get("process_total")
            if not proc_total:
                proc_total = sum_period_buckets(data.get("process_monthly", {}))
            print_table("历史累计按进程明细 (节点:进程)", format_process_bucket(proc_total))
        return

    if scope == "today":
        day_key = now.strftime("%Y-%m-%d")
        title_prefix = f"今日 ({day_key}, {tz_name})"
        node_bucket = data.get("daily", {}).get(day_key, {})
        proc_bucket = data.get("process_daily", {}).get(day_key, {})
    elif scope == "day":
        title_prefix = f"指定日期 ({target}, {tz_name})"
        node_bucket = data.get("daily", {}).get(target, {})
        proc_bucket = data.get("process_daily", {}).get(target, {})
    elif scope == "month":
        title_prefix = f"指定月份 ({target}, {tz_name})"
        node_bucket = data.get("monthly", {}).get(target, {})
        proc_bucket = data.get("process_monthly", {}).get(target, {})
    elif scope == "year":
        title_prefix = f"{target} 年 ({tz_name})"
        node_bucket = sum_period_buckets(data.get("monthly", {}), f"{target}-")
        proc_bucket = sum_period_buckets(data.get("process_monthly", {}), f"{target}-")
    else:
        raise ValueError(f"unknown scope: {scope}")

    print_table(f"{title_prefix} 各节点代理流量", node_bucket)
    if verbose:
        print_table(f"{title_prefix} 按进程明细 (节点:进程)", format_process_bucket(proc_bucket))


def main():
    args = sys.argv[1:]
    verbose = False
    live_flag = False
    pos = []

    for a in args:
        if a in ("-h", "--help"):
            print_usage()
            return
        if a in ("-v", "--verbose", "--detail"):
            verbose = True
        elif a in ("-l", "--live"):
            live_flag = True
        elif a in ("-lv", "-vl"):
            live_flag = True
            verbose = True
        elif a.startswith("-"):
            print(f"未知选项: {a}\n", file=sys.stderr)
            print_usage()
            sys.exit(2)
        else:
            pos.append(a)

    if len(pos) > 1:
        print(f"参数过多: {' '.join(pos)}\n", file=sys.stderr)
        print_usage()
        sys.exit(2)

    if live_flag:
        if pos and pos[0] != "live":
            print(f"live 模式不能与范围参数 '{pos[0]}' 同时使用\n", file=sys.stderr)
            print_usage()
            sys.exit(2)
        show_live(detail=verbose)
        return

    if not pos:
        show_stats(scope="today", verbose=verbose)
    elif pos[0] == "live":
        show_live(detail=verbose)
    elif pos[0] == "total":
        show_stats(scope="total", verbose=verbose)
    elif re.fullmatch(r"\d{4}-\d{2}-\d{2}", pos[0]):
        try:
            datetime.date.fromisoformat(pos[0])
        except ValueError:
            print(f"无效日期: {pos[0]}\n", file=sys.stderr)
            sys.exit(2)
        show_stats(scope="day", target=pos[0], verbose=verbose)
    elif re.fullmatch(r"\d{4}-\d{2}", pos[0]):
        mon = int(pos[0][5:7])
        if not (1 <= mon <= 12):
            print(f"无效月份: {pos[0]}\n", file=sys.stderr)
            sys.exit(2)
        show_stats(scope="month", target=pos[0], verbose=verbose)
    elif re.fullmatch(r"\d{4}", pos[0]):
        show_stats(scope="year", target=pos[0], verbose=verbose)
    else:
        print(f"未知参数: {pos[0]}\n", file=sys.stderr)
        print_usage()
        sys.exit(2)


if __name__ == "__main__":
    main()
EOF
sudo chmod 0755 /usr/local/bin/mihomo-traffic
```

#### 3. 注册 `systemd` 服务并设为开机自启
```bash
sudo tee /etc/systemd/system/mihomo-trafficd.service >/dev/null << 'EOF'
[Unit]
Description=mihomo Per-Node Persistent Traffic Collector
After=mihomo.service
Wants=mihomo.service

[Service]
Type=simple
Environment=TZ=Asia/Shanghai
Environment=MIHOMO_TRAFFIC_TZ=Asia/Shanghai
StateDirectory=mihomo-traffic
ExecStart=/usr/local/bin/mihomo-trafficd
ExecReload=/usr/bin/kill -USR1 $MAINPID
Restart=on-failure
RestartSec=3s

[Install]
WantedBy=multi-user.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable --now mihomo-trafficd
```

* **本步验证**：
  ```bash
  # 1. 确认守护进程运行正常且账本文件已创建
  sudo systemctl status mihomo-trafficd --no-pager
  ls -la /var/lib/mihomo-traffic/stats.json

  # 2. 触发一次代理请求并无中断即时落盘，查看统计表与实时连接汇总
  mihomo-run curl -s https://ipinfo.io/json >/dev/null
  sleep 2
  sudo systemctl reload mihomo-trafficd
  sleep 1
  mihomo-traffic
  mihomo-traffic live
  ```
  确认 `mihomo-traffic` 中各节点代理流量正常累加（不含 `DIRECT`），且 `mihomo-traffic live` 可按节点汇总当前全部活跃连接。

#### 4. 日常查询速查与误差说明
| 命令 | 作用 |
| :--- | :--- |
| `mihomo-traffic [-v]` | 查看今日各节点代理流量（加 `-v` / `--verbose` 附带今日按进程明细） |
| `mihomo-traffic 2026-12-26 [-v]` | 查看指定日期（`YYYY-MM-DD`）各节点代理流量（加 `-v` 附带按进程明细） |
| `mihomo-traffic 2026-12 [-v]` | 查看指定月份（`YYYY-MM`）各节点代理流量（加 `-v` 附带按进程明细） |
| `mihomo-traffic 2026 [-v]` | 查看指定年份（`YYYY`）各节点代理流量（加 `-v` 附带按进程明细） |
| `mihomo-traffic total [-v]` | 查看历史累计各节点代理流量（加 `-v` 附带历史累计按进程明细） |
| `mihomo-traffic live`（或 `-l`） | 一眼查看当前活跃连接按节点汇总（含连接数、进程数、`DIRECT` 与代理节点小计） |
| `mihomo-traffic live -v` | 查看当前活跃连接的节点汇总、按进程汇总，以及按同进程同目标自动合并的连接明细（含持续时长） |
| `sudo systemctl reload mihomo-trafficd` | 不重启服务，立即将内存增量写入 `/var/lib/mihomo-traffic/stats.json` |

* **误差说明**：本地采集的是解密后的应用层载荷字节，通常比节点服务商后台少约 **5%–15%**（协议封装、TCP/IP 报头及极短连接轮询间隙开销），且部分服务商按倍率计费；适合盯日/月趋势和定位偷跑进程，最终套餐额度请以服务商后台为准。


---

## 四、 节点三层检测与 `wsl-mihomo-doctor` 一键体检

### 1. 安装并运行 `wsl-mihomo-doctor` 全局体检命令
将配套脚本 `wsl-mihomo-doctor.sh` 安装到 `/usr/local/bin/wsl-mihomo-doctor`（务必使用**普通用户身份**运行，不要加 `sudo`，以便准确校验用户 Shell、`~/.local/mihomo-shims`、`~/.local/bin/git` 与 `xdg-mime`）：

```bash
# 在当前文档所在目录（workstation/wsl-mihomo/）直接安装：
bash -n ./wsl-mihomo-doctor.sh
sudo install -m 0755 ./wsl-mihomo-doctor.sh /usr/local/bin/wsl-mihomo-doctor

# 若脚本暂存在 Windows 的 Downloads 目录，可将 ./wsl-mihomo-doctor.sh 替换为：
# /mnt/c/Users/你的Win11用户名/Downloads/wsl-mihomo-doctor.sh
```

* **全量一键体检**（自动检查 WSL 隔离、`.wslconfig`、`/etc/wsl.conf`、`mihomo` 核心与 `nodes.d` 聚合、TUN 路由、当前活跃节点 TCP 与协议握手、海外出口与分流、系统/Shell 时区与出口 IP 时区对齐、UTC 时钟漂移、Fake-IP DNS 与 AAAA 抑制、IPv6 阻断、3 层默认浏览器锁定、Chrome 策略、`chrome`/`git` 封装、`~/.local/mihomo-shims` 中全部 CLI 垫片与实时 `/connections` 路由）：
  ```bash
  # 默认校验任意非 CN 海外出口并与当前出口 IP 时区自动对齐
  wsl-mihomo-doctor

  # 如需严格锁定特定出口国家（例如美国 US 或日本 JP），附加 --country 参数
  wsl-mihomo-doctor --country US
  ```
* **仅做离线本地静态检查**（不发起外网请求）：
  ```bash
  wsl-mihomo-doctor --offline
  ```

### 2. 代理节点三层检测方法
* **第一层（服务端可达性，脚本已内置）**：直连测试活跃节点 `server:port` 的 TCP 握手（UDP 类协议如 Hysteria2 自动跳过并在第二层校验），快速区分是节点地址/端口不可达还是本地配置异常。
* **第二层（协议握手与出口核验，脚本已内置）**：自动通过控制器 API（携带 Bearer `secret`）查询 `PROXY` 当前选中的活跃节点，经 `/providers/proxies/local-nodes/<节点>/healthcheck` 测真实协议握手延迟，再经 `127.0.0.1:20809`（`local-http`）访问 `ipinfo.io/json` 核验海外出口国家、城市、时区对齐与分流一致性。
* **第三层（IP 纯净度与浏览器防泄漏，在 WSL Chrome 手动核验）**：
  运行以下命令后台静默打开检测页（Zsh 中 URL 务必加单引号）：
  ```bash
  chrome 'https://cleanip.io' 'https://ipleak.net' 'https://ping0.cc'
  ```
  核对要点：
  * `cleanip.io`：OpenAI / Claude / Gemini 地区均受支持，无 DNS/WebRTC 泄漏；
  * `ipleak.net`：IP 与 DNS 全部对齐当前代理节点所在国家/地区（无国内地址），WebRTC 无本地或真实 IP 暴露，无 IPv6 泄漏；
  * `ping0.cc`（或 `scamalytics.com`）：查看出口 IP 风险分与类型（住宅/原生/机房）供参考。

### 3. 人工闭环与宿主机反向验收
1. **CLI 弹窗与实时路由闭环**：在 WSL2 终端运行 `xdg-open 'https://ipleak.net'`，确认弹出的是 **WSL2 Linux Chrome**（而非 Win11 浏览器）；保持页面打开再执行一次 `wsl-mihomo-doctor`，确认第 4 节末尾显示 `confirmed X active Chrome connection(s) routed via PROXY (...)`。
2. **宿主机与 VMware 反向验收**：Win11 浏览器仍走日常视频节点正常访问；Win11 PowerShell 确认 `v2rayN` 仅监听 `127.0.0.1` 且 TUN 关闭；VMware Ubuntu 22 桥接网络与 DNS 解析不受影响。

---

## 五、 未来扩展：多节点管理与新增本地应用

### 1. 多节点增删、启停与热切换
* **新增节点**：在 `/etc/mihomo/nodes.d/` 下新建一个独立 `.yaml` 文件（任意协议均可），然后重启触发自动聚合与语法校验：
  ```bash
  sudo systemctl restart mihomo
  ```
* **临时下线单个节点**（改后缀即可，无需注释或删除内容）：
  ```bash
  sudo mv /etc/mihomo/nodes.d/02-jp-tokyo-hy2.yaml /etc/mihomo/nodes.d/02-jp-tokyo-hy2.yaml.disabled
  sudo systemctl restart mihomo
  ```
* **命令行查看与热切换 `PROXY` 活跃节点**（结果由 `store-selected: true` 自动持久化）：
  ```bash
  # 兼容双引号、单引号与无引号 secret，自动忽略行尾注释
  SECRET="$(python3 -c 'import re; m=[re.match(r"^secret:\s*(?:\"([^\"]*)\"|\x27([^\x27]*)\x27|([^#\s]*))", l) for l in open("/etc/mihomo/config.yaml", encoding="utf-8")]; print(next((next(g for g in x.groups() if g is not None) for x in m if x), ""))')"

  # 查看 PROXY 策略组所有节点与当前选中节点
  curl --noproxy '*' -s -H "Authorization: Bearer ${SECRET}" \
    http://127.0.0.1:29090/proxies/PROXY | python3 -m json.tool

  # 切换到指定节点（例如 JP-Tokyo-HY2）
  curl --noproxy '*' -s -X PUT -H "Authorization: Bearer ${SECRET}" \
    -H "Content-Type: application/json" \
    -d '{"name":"JP-Tokyo-HY2"}' \
    http://127.0.0.1:29090/proxies/PROXY
  ```
  *(切换节点若跨时区，如从美西切到美东或日本，同步调整 `/etc/localtime`、`/etc/timezone`、`/etc/environment` 及双 Shell 的 `TZ` 并冷重启即可，随后可用 `wsl-mihomo-doctor --country JP` 验收。)*

### 2. 新增走代理的本地应用（AI 或非 AI 通用）
1. **新增命令行工具（任意 AI 或非 AI CLI / 脚本工具）——最推荐**
   * **长期自动走代理**：直接在 `~/.local/mihomo-shims/` 下新建同名垫片（**切勿**在 `mihomo` 规则里按 `PROCESS-NAME,node` 或 `python3` 拦截，否则会把所有本地开发脚本一并送入代理）：
     ```bash
     cat > "$HOME/.local/mihomo-shims/my-new-cli" << 'EOF'
     #!/usr/bin/env bash
     exec /usr/local/bin/mihomo-run my-new-cli "$@"
     EOF
     chmod 0755 "$HOME/.local/mihomo-shims/my-new-cli"
     ```
   * **临时单次走代理**（无需建垫片）：直接通过 `mihomo-run` 包装任意命令执行，例如 `mihomo-run curl -s https://ipinfo.io/json` 或 `mihomo-run gh auth login`。
2. **支持配置 HTTP 代理的 IDE / 桌面客户端 / 独立脚本**
   直接在应用自身的网络设置中将 HTTP/HTTPS 代理指向 `http://127.0.0.1:20809`（即 `local-http` 入站，无需改动 `config.yaml`）。
3. **不支持代理设置的独立桌面软件（GUI 应用）**
   在 `/etc/mihomo/config.yaml` 规则第 3 部分追加进程名或路径正则，再执行 `sudo systemctl restart mihomo`：
   ```yaml
     - PROCESS-NAME,你的应用进程名,PROXY
     - PROCESS-PATH-REGEX,^/opt/你的应用目录/.*,PROXY
   ```
4. **按域名兜底（防止子进程或后台更新器漏网）**
   在规则第 5 部分追加：
   ```yaml
     - DOMAIN-SUFFIX,新应用域名.com,PROXY
   ```

---

## 六、 日常维护、软件更新与移机复刻

### 1. 日常维护与账号习惯
* **Ubuntu 系统更新与镜像源**：保持 `apt-daily.timer` 开启即可；得益于 `MATCH,DIRECT` 与国内镜像直连规则，系统安全补丁与包安装全部走物理网卡直连，**0 消耗美国 AI 节点流量**。
* **Win11 休眠唤醒后时钟漂移校准**：若 `wsl-mihomo-doctor` 提示 UTC 漂移超过 30 秒，先在 Win11 管理员 PowerShell 校时，再在 WSL2 同步或冷重启：
  ```bash
  sudo hwclock -s --utc
  ```
  *(若仍有偏移，在 Win11 PowerShell 执行 `wsl --shutdown` 重启 WSL2 即可重新向宿主机对齐精确 UTC。)*
* **账号与 IP 卫生**：保持固定美国节点 + 稳定 Chrome Profile，避免频繁跨州切换 IP 或每次都无痕重新登录。

### 2. 软件更新策略
* **更新 Linux Chrome**：直接运行 `sudo apt update && sudo apt upgrade -y google-chrome-stable`（`DIRECT` 直连拉取，0 消耗美国节点流量）；若遇网络超时，在 Win11 下载最新 `.deb` 覆盖安装即可。
* **更新 mihomo 内核**：在 Win11 下载新版 `mihomo-linux-amd64-*.gz`，解压后使用 `sudo install -m 0755 /tmp/mihomo /usr/local/bin/mihomo && sudo systemctl restart mihomo` 覆盖更新。

### 3. 换电脑 / 移机复刻清单
备份以下核心文件，在全新 Win11 + WSL2 Ubuntu 24.04 环境中放回并按需重载服务即可快速重建：

| 类别 | 备份路径 | 作用 |
| :--- | :--- | :--- |
| **Win11 WSL 配置** | `%USERPROFILE%\.wslconfig` | NAT 隔离、禁自动代理/DNS 隧道、内核禁 IPv6 |
| **WSL 基础配置** | `/etc/wsl.conf`、`/etc/resolv.conf`、`/etc/environment` | systemd、固定 DNS、禁 Windows 时区覆写与兜底环境变量 |
| **mihomo 主配置与节点** | `/etc/mihomo/config.yaml`、`/etc/mihomo/nodes.d/*.yaml` | 分流规则、Fake-IP DNS 与各单节点独立文件 |
| **mihomo 服务与聚合器** | `/etc/systemd/system/mihomo.service`、`/usr/local/bin/mihomo-build-nodes` | systemd 托管与启动前自动节点聚合脚本 |
| **Chrome 策略与启动器** | `/etc/opt/chrome/policies/managed/anti_leak.json`、`/usr/local/bin/chrome` | 4 项浏览器防泄漏策略与静默后台启动封装 |
| **CLI 垫片与执行器** | `/usr/local/bin/mihomo-run`、`~/.local/mihomo-shims/*` | fail-closed 代理执行器与隔离式 CLI 垫片 |
| **Git 北京时间封装** | `~/.local/bin/git` | 仅对 `git` 注入 `TZ="Asia/Shanghai"` |
| **流量统计与历史账本（可选）** | `/usr/local/bin/mihomo-trafficd`、`/usr/local/bin/mihomo-traffic`、`/etc/systemd/system/mihomo-trafficd.service`、`/var/lib/mihomo-traffic/stats.json` | 按节点持久化流量采集、实时连接汇总与历史流量数据 |
| **双 Shell 与一键体检** | `~/.zshrc`、`~/.bashrc`、`~/.claude/settings.json`、`/usr/local/bin/wsl-mihomo-doctor` | PATH/BROWSER/TZ 持久化与自动化体检工具 |
