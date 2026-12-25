# WSL2 Linux Chrome 顶部系统标题栏排查与长期防重置

记录 WSL2 + WSLg 环境下 Linux Chrome 顶部出现额外系统标题栏的成因、即时处理方法，以及面向常规 `chrome` 与 `laptop-intranet chrome` 两套入口的长期防重置方案。

## 1. 现象与根因

- **现象**：常规 Chrome 窗口标签栏直接顶到最上方（与 Windows / macOS 一致），但 `laptop-intranet chrome` 或全新/重置后的 Chrome 配置目录启动时，标签栏上方多出一条 WSLg 系统标题栏。
- **直接原因**：
  - WSL2/WSLg 环境下 Linux Chrome 以 `--ozone-platform=x11` 运行，X11 窗口管理器为 `Weston WM`（`xprop -root _NET_SUPPORTING_WM_CHECK` → `_NET_WM_NAME = "Weston WM"`，`XDG_CURRENT_DESKTOP` 为空）。
  - Chromium 在 Linux X11 下新建配置目录时，若未显式设置 `browser.custom_chrome_frame`，面对非白名单 WM（`Weston WM`）会默认采用系统原生标题栏（SSD）。
  - `laptop-intranet chrome` 使用独立目录 `--user-data-dir=~/.config/laptop-intranet-chrome`，不共享常规 Chrome（`~/.config/google-chrome`）的 `Preferences`，因此缺少 `"browser": {"custom_chrome_frame": true}`。
- **排除混淆**：WSL 版 `laptop-intranet chrome` 默认附带的 `--ignore-certificate-errors` 只会在**地址栏下方**产生安全提示条，与窗口最顶部的系统标题栏无关。

## 2. 处理方式一：界面手动关闭（即时生效）

适用于窗口已经打开、希望立刻生效的场景：

1. 在 Chrome（常规 `chrome` 或 `laptop-intranet chrome`）窗口的**标签栏空白处右键**；
2. 取消勾选 **Use system title bar and borders（使用系统标题栏和边框）**（或在 `chrome://settings/appearance` 中关闭该开关）。

Chrome 会把 `"browser": {"custom_chrome_frame": true}` 持久化写入当前 Profile 的 `Preferences`：

- 常规 Chrome：`~/.config/google-chrome/<Profile>/Preferences`（如 `Profile 1` 或 `Default`）
- `laptop-intranet chrome`：`~/.config/laptop-intranet-chrome/Default/Preferences`

只要该配置目录不清空重建，后续重启会持续生效。

## 3. 处理方式二：长期防重置（冷启动自动预置与自愈）

为了在**清空/重建配置目录、切换新 Profile 或移机重建**后也不再出现 WSLg 系统标题栏，在两个启动入口中都内置了幂等且并发安全的 `ensure_chrome_custom_frame` 逻辑：

- **锁安全**：检查目标 `--user-data-dir` 下的 `SingletonLock` 符号链接（悬空链接需用 `[ -L ]` 判断）；若指向的 Chrome PID 仍存活，直接跳过，不与运行中实例竞争写 `Preferences`。
- **不污染已有 Profile**：若配置目录中已存在 `Default/Preferences` 或 `Profile */Preferences`（跳过 `System Profile`），仅对其中未开启 `custom_chrome_frame: true` 的文件做原子更新并保持 `0600` 权限，不额外生成空 `Default/` 目录；若已为 `true` 则完全不改写文件。
- **冷启动/重建预置**：若配置目录为空或刚被删除重建，自动创建 `Default/Preferences` 并预置 `{"browser":{"custom_chrome_frame":true}}`（`0600` 权限）；`custom_chrome_frame` 不在 Chrome 的 `protection.macs` 校验列表中，启动后不会被重置。

### 3.1 常规 `chrome`（`/usr/local/bin/chrome`）

权威脚本文件：[chrome-launcher.sh](chrome-launcher.sh)（兼容原有 `setsid -f` 后台静默启动，并自动识别默认 `~/.config/google-chrome` 及手动传入的 `--user-data-dir` 参数）。

安装 / 更新到 `/usr/local/bin/chrome`：

```bash
bash -n /home/lhd/personal/workstation/wsl-chrome/chrome-launcher.sh
sudo install -m 0755 /home/lhd/personal/workstation/wsl-chrome/chrome-launcher.sh /usr/local/bin/chrome
```

> 说明：若仅通过 Windows 开始菜单快捷方式直接拉起 `/usr/bin/google-chrome-stable` 且刚清空过 `~/.config/google-chrome`，按第 2 节手动取消勾选一次，或先在终端执行一次 `chrome` 即可完成持久化。

### 3.2 `laptop-intranet chrome`（`~/.local/bin/laptop-intranet`）

WSL 版 `/home/lhd/.local/bin/laptop-intranet` 已在 `chrome)` 启动前调用同款 `ensure_chrome_custom_frame "$CHROME_PROFILE"`，完整安装与说明已同步至 [ssh-three-machines-tutorial.md](../ssh/ssh-three-machines-tutorial.md) 第 9 节（`desktop` 端使用 Windows 原生 Chrome，无 Linux 系统标题栏问题）。

## 4. 验证命令

```bash
# 1. 检查两套 Chrome 现有 Profile 的 custom_chrome_frame 状态与权限
python3 - <<'PY'
import glob, json, os
for base in ("~/.config/google-chrome", "~/.config/laptop-intranet-chrome"):
    base = os.path.expanduser(base)
    for pat in ("Default/Preferences", "Profile */Preferences"):
        for p in sorted(glob.glob(os.path.join(base, pat))):
            d = json.load(open(p, encoding="utf-8"))
            print(p, "mode=", oct(os.stat(p).st_mode & 0o777),
                  "custom_chrome_frame=", (d.get("browser") or {}).get("custom_chrome_frame"))
PY

# 2. 检查两个启动入口均包含防重置逻辑
grep -q 'custom_chrome_frame' /usr/local/bin/chrome && echo "chrome: OK" || echo "chrome: MISSING"
grep -q 'custom_chrome_frame' "$HOME/.local/bin/laptop-intranet" && echo "laptop-intranet: OK" || echo "laptop-intranet: MISSING"
```
