# WSL / desktop / laptop 三机 SSH 配置、使用与维护教程

适用于：Windows 11 主机（desktop） + WSL2 Ubuntu 24.04（wsl） + Windows 11 笔记本（laptop）。

三个主机统一使用自定义高位 SSH 端口（不使用 22），通过 SSH 密钥实现三机两两免密登录。所有配置变更仅涉及 SSH 服务、SSH 密钥、SSH 客户端配置和入站防火墙规则，不修改代理、mihomo、DNS、路由或全局代理环境变量。

---

## 1. 环境与地址

| 主机名 | 系统 | 登录用户 | 用户目录 | SSH 端口 |
|---|---|---|---|---|
| `wsl` | Ubuntu 24.04 (WSL2) | `lhd` | `/home/lhd` | `2222` |
| `desktop` | Windows 11 | `lhd` | `C:\Users\lhd` | `2223` |
| `laptop` | Windows 11 | `lhd` | `C:\Users\77592` | `2224` |

当前网络地址：

| 项目 | 地址 |
|---|---|
| laptop 局域网 IP | `192.168.88.218` |
| desktop 物理网卡 IPv4 | `192.168.20.137` |
| WSL IP（NAT 地址） | `172.18.255.39` |
| WSL 中 desktop 网关地址 | `172.18.240.1` |

说明：

- WSL 使用 NAT 网络，`.wslconfig` 中 `localhostForwarding=false` 保持不变；Windows 侧通过 **WSL IP** 访问 WSL 的 SSH，而不是 `127.0.0.1`。
- WSL IP 与 WSL 网关在 WSL 重启后可能变化；desktop/laptop 的局域网 IP 若由 DHCP 重新分配也可能变化。变化后的更新方法见“维护”章节。
- Windows 重启后 WSL 不会自动运行；需要先启动一次 WSL 实例，WSL 内的 `sshd` 才会监听 2222。

---

## 2. SSH 连接关系与主机别名

三台机器上的 SSH 客户端别名统一为 `desktop`、`wsl`、`laptop`：

| 客户端机器 | 别名 | 实际连接目标 |
|---|---|---|
| `wsl` | `desktop` | `172.18.240.1:2223`，用户 `lhd` |
| `wsl` | `laptop` | `192.168.88.218:2224`，用户 `lhd` |
| `desktop` | `wsl` | `172.18.255.39:2222`，用户 `lhd` |
| `desktop` | `laptop` | `192.168.88.218:2224`，用户 `lhd` |
| `laptop` | `desktop` | `192.168.20.137:2223`，用户 `lhd` |
| `laptop` | `wsl` | 经 `desktop` 跳转至 `172.18.255.39:2222`，用户 `lhd` |

---

## 3. 配置脚本

以下脚本按机器列出，可直接复制执行。PowerShell 段在管理员 Windows PowerShell 中执行；Git Bash / WSL 段在对应终端执行。每段执行后确认最后的 `STEP_..._OK` 标记，即表示该段配置完成。

### 3.1 wsl 配置脚本

#### 3.1.1 安装并配置 sshd（端口 2222，socket 激活）

```bash
(
  set -euo pipefail
  sudo apt update
  sudo apt install -y openssh-server
  [ -f /etc/ssh/sshd_config.bak ] || sudo cp -a /etc/ssh/sshd_config /etc/ssh/sshd_config.bak
  tmp_cfg=$(mktemp)
  trap 'rm -f "$tmp_cfg" "${tmp_cfg}.pre"' EXIT
  sudo awk '
    BEGIN { in_match = 0; done_port = 0; done_pk = 0 }
    /^[[:space:]]*Match[[:space:]]/ { in_match = 1 }
    !in_match && /^[#[:space:]]*Port[[:space:]]+[0-9]+[[:space:]]*$/ {
      if (!done_port) { print "Port 2222"; done_port = 1 }
      next
    }
    !in_match && /^[#[:space:]]*PubkeyAuthentication[[:space:]]/ {
      if (!done_pk) { print "PubkeyAuthentication yes"; done_pk = 1 }
      next
    }
    { print }
    END { if (!done_port || !done_pk) exit 42 }
  ' /etc/ssh/sshd_config > "$tmp_cfg" || {
    rc=$?
    if [ "$rc" -eq 42 ]; then
      {
        grep -q '^Port 2222$' "$tmp_cfg" || echo 'Port 2222'
        grep -q '^PubkeyAuthentication yes$' "$tmp_cfg" || echo 'PubkeyAuthentication yes'
        cat "$tmp_cfg"
      } > "${tmp_cfg}.pre"
      mv "${tmp_cfg}.pre" "$tmp_cfg"
    else
      exit "$rc"
    fi
  }
  sudo install -m 0644 "$tmp_cfg" /etc/ssh/sshd_config
  if ! sudo sshd -t; then
    echo "ERROR: sshd -t failed, restoring /etc/ssh/sshd_config.bak" >&2
    sudo cp -a /etc/ssh/sshd_config.bak /etc/ssh/sshd_config
    exit 1
  fi
  sudo systemctl daemon-reload
  sudo systemctl stop ssh.service
  sudo systemctl restart ssh.socket
  sudo systemctl start ssh.service
  sleep 1
  sudo sshd -T | grep -E '^(port|pubkeyauthentication) '
  ss -ltn | grep -E ':(22|2222)\b'
  echo "STEP_W_SSHD_OK"
)
```

预期输出包含 `port 2222`、`pubkeyauthentication yes`，`ss` 显示 `0.0.0.0:2222`（若未禁用 IPv6，同时显示 `[::]:2222` 也正常，且不应出现 22 端口），最后 `STEP_W_SSHD_OK`。

#### 3.1.2 确认/生成 WSL 密钥

```bash
(
  set -euo pipefail
  mkdir -p ~/.ssh
  chmod 700 ~/.ssh
  if [ ! -s ~/.ssh/id_ed25519.pub ]; then
    ssh-keygen -t ed25519 -f ~/.ssh/id_ed25519 -N ""
  fi
  chmod 600 ~/.ssh/id_ed25519
  chmod 644 ~/.ssh/id_ed25519.pub
  cat ~/.ssh/id_ed25519.pub
  echo "STEP_W0_OK"
)
```

#### 3.1.3 写入 desktop、laptop 公钥（WSL authorized_keys）

```bash
(
  set -euo pipefail
  mkdir -p ~/.ssh
  chmod 700 ~/.ssh
  touch ~/.ssh/authorized_keys
  chmod 600 ~/.ssh/authorized_keys
  sed -i 's/\r$//' ~/.ssh/authorized_keys

  trim_key() {
    printf '%s' "$1" | tr -d '\r' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//'
  }

  printf 'Paste desktop public key: '
  IFS= read -r DESKTOP_PUB || true
  DESKTOP_PUB="$(trim_key "$DESKTOP_PUB")"
  printf 'Paste laptop public key: '
  IFS= read -r LAPTOP_PUB || true
  LAPTOP_PUB="$(trim_key "$LAPTOP_PUB")"

  KEY_RE='^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521))[[:space:]]+[A-Za-z0-9+/=]+'
  if ! printf '%s\n' "$DESKTOP_PUB" | grep -qE "$KEY_RE"; then
    echo "ERROR: bad desktop key" >&2; exit 1
  fi
  if ! printf '%s\n' "$LAPTOP_PUB" | grep -qE "$KEY_RE"; then
    echo "ERROR: bad laptop key" >&2; exit 1
  fi

  if ! grep -qxF "$DESKTOP_PUB" ~/.ssh/authorized_keys; then
    printf '%s\n' "$DESKTOP_PUB" >> ~/.ssh/authorized_keys
  fi
  if ! grep -qxF "$LAPTOP_PUB" ~/.ssh/authorized_keys; then
    printf '%s\n' "$LAPTOP_PUB" >> ~/.ssh/authorized_keys
  fi
  chmod 600 ~/.ssh/authorized_keys
  N=$(grep -cE "$KEY_RE" ~/.ssh/authorized_keys)
  echo "KEY_COUNT=$N"
  echo "STEP_W1_OK"
)
```

预期 `KEY_COUNT=2`、`STEP_W1_OK`（脚本在子 shell 中运行，若粘贴错误只会打印 `ERROR` 不会关闭终端）。

#### 3.1.4 写 WSL 的 SSH 客户端配置

运行时输入 laptop 局域网 IP（直接回车采用默认 `192.168.88.218`）：

```bash
(
  set -euo pipefail
  mkdir -p ~/.ssh
  chmod 700 ~/.ssh
  touch ~/.ssh/config
  chmod 600 ~/.ssh/config

  WIN_GW=$(ip route show default | awk '{print $3; exit}')
  if [ -z "$WIN_GW" ]; then
    echo "ERROR: no gateway" >&2; exit 1
  fi

  printf 'Paste laptop LAN IP [192.168.88.218]: '
  IFS= read -r LAPTOP_IP || true
  LAPTOP_IP="$(printf '%s' "$LAPTOP_IP" | tr -d '\r' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
  LAPTOP_IP="${LAPTOP_IP:-192.168.88.218}"
  IP_RE='^([0-9]{1,3}\.){3}[0-9]{1,3}$'
  if ! printf '%s\n' "$LAPTOP_IP" | grep -qE "$IP_RE"; then
    echo "ERROR: bad laptop IP: $LAPTOP_IP" >&2; exit 1
  fi

  if grep -qE '^Host[[:space:]]+(desktop|laptop|192\.168\.1\.32)([[:space:]]|$)' ~/.ssh/config; then
    echo "EXISTS: ~/.ssh/config already has desktop/laptop/192.168.1.32, skipped append"
  else
    cat >> ~/.ssh/config <<EOF
Host desktop
    HostName $WIN_GW
    User lhd
    Port 2223
    ServerAliveInterval 30
    ServerAliveCountMax 3

Host laptop
    HostName $LAPTOP_IP
    Port 2224
    User lhd
    ServerAliveInterval 30
    ServerAliveCountMax 3

Host 192.168.1.32
    HostName 192.168.1.32
    User git
    Port 22
    ProxyJump laptop
    ServerAliveInterval 30
    ServerAliveCountMax 3
EOF
  fi
  cat ~/.ssh/config
  echo "STEP_W2_OK"
)
```

预期输出包含 `Host desktop`（HostName 为当前 WSL 网关）、`Host laptop` 与 `Host 192.168.1.32`（`ProxyJump laptop`），最后 `STEP_W2_OK`。

### 3.2 desktop 配置脚本

#### 3.2.1 安装 OpenSSH Server（管理员 PowerShell）

```powershell
& {
  $ErrorActionPreference = "Stop"
  fltmc > $null 2>&1
  if ($LASTEXITCODE) { throw "NOT ADMIN" }
  $cfg = "$env:ProgramData\ssh\sshd_config"
  $svc = Get-Service sshd -EA 0
  $ok = $svc -and (Test-Path $cfg) -and ((Get-Item $cfg).Length -ge 500)
  if (-not $ok) {
    if (-not (Get-Command winget -EA 0)) { throw "WINGET_MISSING" }
    winget install --id Microsoft.OpenSSH.Preview -e `
      --accept-package-agreements `
      --accept-source-agreements `
      --disable-interactivity
    if ($LASTEXITCODE) { throw "WINGET_FAILED" }
  }
  $svc = Get-Service sshd -EA 0
  if (-not $svc) { throw "SSHD_MISSING" }
  Set-Service sshd -StartupType Automatic
  if ($svc.Status -ne "Running") { Start-Service sshd }
  if (-not (Test-Path $cfg)) { throw "CFG_MISSING" }
  Write-Host "STEP_D1A_OK"
}
```

#### 3.2.2 配置端口 2223（管理员 PowerShell）

```powershell
& {
  $ErrorActionPreference = "Stop"
  fltmc > $null 2>&1
  if ($LASTEXITCODE) { throw "NOT ADMIN" }
  $cfg = "$env:ProgramData\ssh\sshd_config"
  if (-not (Test-Path $cfg)) { throw "CFG_MISSING" }
  $bak = "$cfg.bak"
  if (-not (Test-Path $bak)) { Copy-Item -Path $cfg -Destination $bak -Force }
  $lines = Get-Content $cfg
  if ($lines.Count -lt 20) { throw "CFG_SMALL" }
  $inMatch = $false
  $keep = @()
  foreach ($ln in $lines) {
    if ($ln -match '^\s*Match\b') { $inMatch = $true }
    if (-not $inMatch -and ($ln -match '^\s*#?\s*Port\b' -or $ln -match '^\s*#?\s*PubkeyAuthentication\b')) {
      continue
    }
    $keep += $ln
  }
  $out = @("Port 2223", "PubkeyAuthentication yes") + $keep
  $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
  [System.IO.File]::WriteAllLines($cfg, [string[]]$out, $utf8NoBom)
  $svcInfo = Get-CimInstance Win32_Service -Filter "Name='sshd'" -EA 0
  $sshdExe = ($svcInfo.PathName -replace '^\s*"?([^"]+?\.exe).*$', '$1')
  if ($sshdExe -and (Test-Path $sshdExe)) {
    & $sshdExe -t
    if ($LASTEXITCODE -ne 0) {
      Copy-Item -Path $bak -Destination $cfg -Force
      throw "SSHD_CONFIG_INVALID_RESTORED"
    }
  }
  Restart-Service sshd
  Start-Sleep -Seconds 2
  Select-String -Path $cfg -Pattern '^(Port|PubkeyAuthentication) '
  $p = Get-NetTCPConnection -State Listen -LocalPort 2223 -EA 0
  if (-not $p) { throw "PORT_2223_DOWN" }
  $p22 = Get-NetTCPConnection -State Listen -LocalPort 22 -EA 0
  if ($p22) {
    $pids = $p22 | Select-Object -ExpandProperty OwningProcess -Unique
    $pr = Get-Process -Id $pids -EA 0 | Where-Object { $_.ProcessName -match "sshd" }
    if ($pr) { throw "SSHD_ON_22" }
  }
  Write-Host "STEP_D1B_OK"
}
```

#### 3.2.3 防火墙放行 2223（管理员 PowerShell）

规则采用 `Profile Any` 以同时覆盖归属 `Public` 配置文件的 WSL 虚拟网卡（`vEthernet (WSL)`）与物理网卡，并通过 `RemoteAddress` 白名单仅放行局域网/私网及 WSL NAT 网段来源（`LocalSubnet`、`192.168.0.0/16`、`172.16.0.0/12`、`10.0.0.0/8`）：

```powershell
& {
  $ErrorActionPreference = "Stop"
  fltmc > $null 2>&1
  if ($LASTEXITCODE) { throw "NOT ADMIN" }
  $remote = @("LocalSubnet", "192.168.0.0/16", "172.16.0.0/12", "10.0.0.0/8")
  $fw = @{
    Name = "sshd-2223"
    DisplayName = "OpenSSH 2223"
    Enabled = "True"
    Direction = "Inbound"
    Profile = "Any"
    Protocol = "TCP"
    Action = "Allow"
    LocalPort = 2223
    RemoteAddress = $remote
  }
  if (-not (Get-NetFirewallRule -Name $fw.Name -EA 0)) {
    New-NetFirewallRule @fw | Out-Null
  } else {
    Set-NetFirewallRule -Name $fw.Name -Enabled True -Profile Any -RemoteAddress $remote | Out-Null
  }
  $r = Get-NetFirewallRule -Name $fw.Name -EA 0
  if (-not $r) { throw "RULE_MISSING" }
  $r | Format-Table Name, DisplayName, Enabled, Profile, Direction
  $r | Get-NetFirewallAddressFilter | Format-Table LocalAddress, RemoteAddress
  Disable-NetFirewallRule -Name "OpenSSH-Server-In-TCP" -EA 0
  Write-Host "STEP_D2_OK"
}
```

#### 3.2.4 生成/查看 desktop 公钥（Git Bash）

```bash
(
  set -euo pipefail
  mkdir -p ~/.ssh
  chmod 700 ~/.ssh
  if [ ! -s ~/.ssh/id_ed25519.pub ]; then
    ssh-keygen -t ed25519 -f ~/.ssh/id_ed25519 -N "" >/dev/null
  fi
  chmod 600 ~/.ssh/id_ed25519
  chmod 644 ~/.ssh/id_ed25519.pub
  cat ~/.ssh/id_ed25519.pub
  echo "STEP_D3_OK"
)
```

#### 3.2.5 写入 WSL、laptop 公钥（管理员 PowerShell）

说明：本脚本按当前账户是否属于管理员组决定写入 `C:\ProgramData\ssh\administrators_authorized_keys`（desktop 登录用户 `lhd` 为管理员）。若日后用其他管理员账户提权为非管理员用户配置，需直接写入目标用户的 `~/.ssh/authorized_keys`。

```powershell
& {
  $ErrorActionPreference = "Stop"
  fltmc > $null 2>&1
  if ($LASTEXITCODE) { throw "NOT ADMIN" }
  $adm = [bool]((whoami /groups) -match "S-1-5-32-544")
  $dir = Join-Path $env:USERPROFILE ".ssh"
  $ak = "$env:ProgramData\ssh\administrators_authorized_keys"
  if (-not $adm) { $ak = Join-Path $dir "authorized_keys" }
  Write-Host "AK_PATH=$ak"
  Write-Host "ADMIN_USER=$adm"
  $k1 = (Read-Host "Paste WSL public key").Trim()
  $k2 = (Read-Host "Paste laptop public key").Trim()
  $pat = '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521))\s+\S+'
  if ($k1 -notmatch $pat) { throw "BAD_WSL_KEY" }
  if ($k2 -notmatch $pat) { throw "BAD_LAPTOP_KEY" }
  New-Item -ItemType Directory -Force $dir | Out-Null
  New-Item -ItemType Directory -Force (Split-Path $ak) | Out-Null
  if (-not (Test-Path $ak)) {
    New-Item -ItemType File -Path $ak -Force | Out-Null
  }
  $old = @(Get-Content $ak -EA 0)
  foreach ($k in @($k1, $k2)) {
    if ($old -notcontains $k) {
      Add-Content $ak $k -Encoding ascii
      $old += $k
    }
  }
  if ($adm) {
    icacls $ak /inheritance:r /grant "*S-1-5-32-544:F" | Out-Null
  } else {
    $u = $env:USERNAME
    icacls $ak /inheritance:r /grant "${u}:F" | Out-Null
  }
  icacls $ak /grant "*S-1-5-18:F" | Out-Null
  $n = @(Get-Content $ak | Where-Object { $_.Trim() }).Count
  Write-Host "KEY_COUNT=$n"
  if ($n -lt 2) { throw "LESS_THAN_2_KEYS" }
  Restart-Service sshd
  Write-Host "STEP_D4_OK"
}
```

#### 3.2.6 写 desktop 客户端配置（Git Bash）

运行时依次输入 WSL IP（回车默认 `172.18.255.39`）与 laptop 局域网 IP（回车默认 `192.168.88.218`）；`Host wsl` 内置 `HostKeyAlias wsl-local`，避免 WSL 重启换 IP 后反复提示主机指纹：

```bash
(
  set -euo pipefail
  mkdir -p ~/.ssh
  chmod 700 ~/.ssh
  touch ~/.ssh/config
  chmod 600 ~/.ssh/config

  trim_val() {
    printf '%s' "$1" | tr -d '\r' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//'
  }

  printf 'Paste WSL IP [172.18.255.39]: '
  IFS= read -r WSL_IP || true
  WSL_IP="$(trim_val "$WSL_IP")"
  WSL_IP="${WSL_IP:-172.18.255.39}"

  printf 'Paste laptop LAN IP [192.168.88.218]: '
  IFS= read -r LAPTOP_IP || true
  LAPTOP_IP="$(trim_val "$LAPTOP_IP")"
  LAPTOP_IP="${LAPTOP_IP:-192.168.88.218}"

  IP_RE='^([0-9]{1,3}\.){3}[0-9]{1,3}$'
  if ! printf '%s\n' "$WSL_IP" | grep -qE "$IP_RE"; then
    echo "ERROR: bad WSL IP: $WSL_IP" >&2; exit 1
  fi
  if ! printf '%s\n' "$LAPTOP_IP" | grep -qE "$IP_RE"; then
    echo "ERROR: bad laptop IP: $LAPTOP_IP" >&2; exit 1
  fi

  if grep -qE '^Host[[:space:]]+(wsl|laptop|192\.168\.1\.32)([[:space:]]|$)' ~/.ssh/config; then
    echo "EXISTS: ~/.ssh/config already has wsl/laptop/192.168.1.32, skipped append"
  else
    cat >> ~/.ssh/config <<EOF
Host wsl
    HostName $WSL_IP
    HostKeyAlias wsl-local
    Port 2222
    User lhd
    ServerAliveInterval 30
    ServerAliveCountMax 3

Host laptop
    HostName $LAPTOP_IP
    Port 2224
    User lhd
    ServerAliveInterval 30
    ServerAliveCountMax 3

Host 192.168.1.32
    HostName 192.168.1.32
    User git
    Port 22
    ProxyJump laptop
    ServerAliveInterval 30
    ServerAliveCountMax 3
EOF
  fi
  cat ~/.ssh/config
  echo "STEP_D5_OK"
)
```

### 3.3 laptop 配置脚本

#### 3.3.1 安装/启用 OpenSSH Server（管理员 PowerShell）

```powershell
& {
  $ErrorActionPreference = "Stop"
  fltmc > $null 2>&1
  if ($LASTEXITCODE) { throw "NOT ADMIN" }
  Write-Host "USER=$env:USERNAME"
  Write-Host "PROFILE=$env:USERPROFILE"
  if ($env:USERPROFILE -ne "C:\Users\77592") {
    throw "PROFILE_NOT_77592"
  }
  $cfg = "$env:ProgramData\ssh\sshd_config"
  $svc = Get-Service sshd -EA 0
  $ok = $svc -and (Test-Path $cfg) -and ((Get-Item $cfg).Length -ge 500)
  if (-not $ok) {
    if (-not (Get-Command winget -EA 0)) { throw "WINGET_MISSING" }
    winget install --id Microsoft.OpenSSH.Preview -e `
      --accept-package-agreements `
      --accept-source-agreements `
      --disable-interactivity
    if ($LASTEXITCODE) { throw "WINGET_FAILED" }
  }
  $svc = Get-Service sshd -EA 0
  if (-not $svc) { throw "SSHD_MISSING" }
  Set-Service sshd -StartupType Automatic
  if ($svc.Status -ne "Running") { Start-Service sshd }
  if (-not (Test-Path $cfg)) { throw "CFG_MISSING" }
  Write-Host "STEP_L1A_OK"
}
```

#### 3.3.2 配置端口 2224（管理员 PowerShell）

```powershell
& {
  $ErrorActionPreference = "Stop"
  fltmc > $null 2>&1
  if ($LASTEXITCODE) { throw "NOT ADMIN" }
  $cfg = "$env:ProgramData\ssh\sshd_config"
  if (-not (Test-Path $cfg)) { throw "CFG_MISSING" }
  $bak = "$cfg.bak"
  if (-not (Test-Path $bak)) { Copy-Item -Path $cfg -Destination $bak -Force }
  $lines = Get-Content $cfg
  if ($lines.Count -lt 20) { throw "CFG_SMALL" }
  $inMatch = $false
  $keep = @()
  foreach ($ln in $lines) {
    if ($ln -match '^\s*Match\b') { $inMatch = $true }
    if (-not $inMatch -and ($ln -match '^\s*#?\s*Port\b' -or $ln -match '^\s*#?\s*PubkeyAuthentication\b')) {
      continue
    }
    $keep += $ln
  }
  $out = @("Port 2224", "PubkeyAuthentication yes") + $keep
  $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
  [System.IO.File]::WriteAllLines($cfg, [string[]]$out, $utf8NoBom)
  $svcInfo = Get-CimInstance Win32_Service -Filter "Name='sshd'" -EA 0
  $sshdExe = ($svcInfo.PathName -replace '^\s*"?([^"]+?\.exe).*$', '$1')
  if ($sshdExe -and (Test-Path $sshdExe)) {
    & $sshdExe -t
    if ($LASTEXITCODE -ne 0) {
      Copy-Item -Path $bak -Destination $cfg -Force
      throw "SSHD_CONFIG_INVALID_RESTORED"
    }
  }
  Restart-Service sshd
  Start-Sleep -Seconds 2
  Select-String -Path $cfg -Pattern '^(Port|PubkeyAuthentication) '
  $p = Get-NetTCPConnection -State Listen -LocalPort 2224 -EA 0
  if (-not $p) { throw "PORT_2224_DOWN" }
  $p22 = Get-NetTCPConnection -State Listen -LocalPort 22 -EA 0
  if ($p22) {
    $pids = $p22 | Select-Object -ExpandProperty OwningProcess -Unique
    $pr = Get-Process -Id $pids -EA 0 | Where-Object { $_.ProcessName -match "sshd" }
    if ($pr) { throw "SSHD_ON_22" }
  }
  Write-Host "STEP_L1B_OK"
}
```

#### 3.3.3 防火墙放行 2224（管理员 PowerShell）

规则采用 `Profile Any` 并通过 `RemoteAddress` 白名单仅放行局域网/私网来源；专用网络收窄、外出公共 Wi-Fi 启停见第 6.4 节，关闭密码登录见第 8.3 节：

```powershell
& {
  $ErrorActionPreference = "Stop"
  fltmc > $null 2>&1
  if ($LASTEXITCODE) { throw "NOT ADMIN" }
  $remote = @("LocalSubnet", "192.168.0.0/16", "172.16.0.0/12", "10.0.0.0/8")
  $fw = @{
    Name = "sshd-2224"
    DisplayName = "OpenSSH 2224"
    Enabled = "True"
    Direction = "Inbound"
    Profile = "Any"
    Protocol = "TCP"
    Action = "Allow"
    LocalPort = 2224
    RemoteAddress = $remote
  }
  if (-not (Get-NetFirewallRule -Name $fw.Name -EA 0)) {
    New-NetFirewallRule @fw | Out-Null
  } else {
    Set-NetFirewallRule -Name $fw.Name -Enabled True -Profile Any -RemoteAddress $remote | Out-Null
  }
  $r = Get-NetFirewallRule -Name $fw.Name -EA 0
  if (-not $r) { throw "RULE_MISSING" }
  $r | Format-Table Name, DisplayName, Enabled, Profile, Direction
  $r | Get-NetFirewallAddressFilter | Format-Table LocalAddress, RemoteAddress
  Disable-NetFirewallRule -Name "OpenSSH-Server-In-TCP" -EA 0
  Write-Host "STEP_L2_OK"
}
```

#### 3.3.4 生成/查看 laptop 公钥（Git Bash）

```bash
(
  set -euo pipefail
  echo "HOME=$HOME"
  case "$HOME" in
    /c/Users/77592) ;;
    *) echo "ERROR: HOME is not /c/Users/77592" >&2; exit 1 ;;
  esac
  mkdir -p ~/.ssh
  chmod 700 ~/.ssh
  if [ ! -s ~/.ssh/id_ed25519.pub ]; then
    ssh-keygen -t ed25519 -f ~/.ssh/id_ed25519 -N "" >/dev/null
  fi
  chmod 600 ~/.ssh/id_ed25519
  chmod 644 ~/.ssh/id_ed25519.pub
  cat ~/.ssh/id_ed25519.pub
  echo "STEP_L3_OK"
)
```

#### 3.3.5 写入 WSL、desktop 公钥（管理员 PowerShell）

说明：laptop 登录用户 `lhd` 为管理员，写入 `C:\ProgramData\ssh\administrators_authorized_keys`；若为非管理员账户配置，需写入目标用户的 `~/.ssh/authorized_keys`。

```powershell
& {
  $ErrorActionPreference = "Stop"
  fltmc > $null 2>&1
  if ($LASTEXITCODE) { throw "NOT ADMIN" }
  $adm = [bool]((whoami /groups) -match "S-1-5-32-544")
  $dir = Join-Path $env:USERPROFILE ".ssh"
  $ak = "$env:ProgramData\ssh\administrators_authorized_keys"
  if (-not $adm) { $ak = Join-Path $dir "authorized_keys" }
  Write-Host "AK_PATH=$ak"
  Write-Host "ADMIN_USER=$adm"
  $k1 = (Read-Host "Paste WSL public key").Trim()
  $k2 = (Read-Host "Paste desktop public key").Trim()
  $pat = '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521))\s+\S+'
  if ($k1 -notmatch $pat) { throw "BAD_WSL_KEY" }
  if ($k2 -notmatch $pat) { throw "BAD_DESKTOP_KEY" }
  New-Item -ItemType Directory -Force $dir | Out-Null
  New-Item -ItemType Directory -Force (Split-Path $ak) | Out-Null
  if (-not (Test-Path $ak)) {
    New-Item -ItemType File -Path $ak -Force | Out-Null
  }
  $old = @(Get-Content $ak -EA 0)
  foreach ($k in @($k1, $k2)) {
    if ($old -notcontains $k) {
      Add-Content $ak $k -Encoding ascii
      $old += $k
    }
  }
  if ($adm) {
    icacls $ak /inheritance:r /grant "*S-1-5-32-544:F" | Out-Null
  } else {
    $u = $env:USERNAME
    icacls $ak /inheritance:r /grant "${u}:F" | Out-Null
  }
  icacls $ak /grant "*S-1-5-18:F" | Out-Null
  $n = @(Get-Content $ak | Where-Object { $_.Trim() }).Count
  Write-Host "KEY_COUNT=$n"
  if ($n -lt 2) { throw "LESS_THAN_2_KEYS" }
  Restart-Service sshd
  Write-Host "STEP_L4_OK"
}
```

#### 3.3.6 写 laptop 客户端配置（Git Bash）

运行时依次输入 desktop 物理 IP（回车默认 `192.168.20.137`）和 WSL IP（回车默认 `172.18.255.39`）；`Host wsl` 内置 `HostKeyAlias wsl-local`：

```bash
(
  set -euo pipefail
  mkdir -p ~/.ssh
  chmod 700 ~/.ssh
  touch ~/.ssh/config
  chmod 600 ~/.ssh/config

  trim_val() {
    printf '%s' "$1" | tr -d '\r' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//'
  }

  printf 'Paste desktop LAN IP [192.168.20.137]: '
  IFS= read -r DESKTOP_IP || true
  DESKTOP_IP="$(trim_val "$DESKTOP_IP")"
  DESKTOP_IP="${DESKTOP_IP:-192.168.20.137}"

  printf 'Paste WSL IP [172.18.255.39]: '
  IFS= read -r WSL_IP || true
  WSL_IP="$(trim_val "$WSL_IP")"
  WSL_IP="${WSL_IP:-172.18.255.39}"

  IP_RE='^([0-9]{1,3}\.){3}[0-9]{1,3}$'
  if ! printf '%s\n' "$DESKTOP_IP" | grep -qE "$IP_RE"; then
    echo "ERROR: bad desktop IP: $DESKTOP_IP" >&2; exit 1
  fi
  if ! printf '%s\n' "$WSL_IP" | grep -qE "$IP_RE"; then
    echo "ERROR: bad WSL IP: $WSL_IP" >&2; exit 1
  fi

  if grep -qE '^Host[[:space:]]+(desktop|wsl)([[:space:]]|$)' ~/.ssh/config; then
    echo "EXISTS: ~/.ssh/config already has desktop/wsl, skipped append"
  else
    cat >> ~/.ssh/config <<EOF
Host desktop
    HostName $DESKTOP_IP
    User lhd
    Port 2223
    ServerAliveInterval 30
    ServerAliveCountMax 3

Host wsl
    HostName $WSL_IP
    HostKeyAlias wsl-local
    Port 2222
    User lhd
    ProxyJump desktop
    ServerAliveInterval 30
    ServerAliveCountMax 3
EOF
  fi
  cat ~/.ssh/config
  echo "STEP_L5_OK"
)
```

---

## 4. 密钥与文件路径

### 4.1 三台机器的公私钥

| 主机 | 私钥 | 公钥 |
|---|---|---|
| `wsl` | `/home/lhd/.ssh/id_ed25519` | `/home/lhd/.ssh/id_ed25519.pub` |
| `desktop` | `C:\Users\lhd\.ssh\id_ed25519` | `C:\Users\lhd\.ssh\id_ed25519.pub` |
| `laptop` | `C:\Users\77592\.ssh\id_ed25519` | `C:\Users\77592\.ssh\id_ed25519.pub` |

Git Bash 中的 `$HOME`：

- desktop：`/c/Users/lhd`
- laptop：`/c/Users/77592`

### 4.2 各机器被登录时读取的 authorized_keys

| 目标主机 | authorized_keys 路径 | 包含的公钥 |
|---|---|---|
| `wsl` | `/home/lhd/.ssh/authorized_keys` | desktop、laptop 的公钥 |
| `desktop` | `C:\ProgramData\ssh\administrators_authorized_keys` | wsl、laptop 的公钥 |
| `laptop` | `C:\ProgramData\ssh\administrators_authorized_keys` | wsl、desktop 的公钥 |

说明：

- desktop 与 laptop 的 `lhd` 均为管理员账户，Windows OpenSSH 对管理员账户读取：
  `C:\ProgramData\ssh\administrators_authorized_keys`。
- 该文件仅允许管理员组和 SYSTEM 访问，权限维护命令（管理员 PowerShell）：

```powershell
icacls "C:\ProgramData\ssh\administrators_authorized_keys" /inheritance:r /grant "*S-1-5-32-544:F" /grant "*S-1-5-18:F"
```

- WSL 的 `authorized_keys` 权限保持：

```bash
chmod 700 ~/.ssh
chmod 600 ~/.ssh/authorized_keys
```

### 4.3 各机器 SSH 客户端配置路径

| 主机 | 客户端配置 |
|---|---|
| `wsl` | `/home/lhd/.ssh/config` |
| `desktop`（Git Bash） | `C:\Users\lhd\.ssh\config`（`~/.ssh/config`） |
| `laptop`（Git Bash） | `C:\Users\77592\.ssh\config`（`~/.ssh/config`） |

---

## 5. 各机器服务端配置

### 5.1 wsl（Ubuntu 24.04）

服务端：OpenSSH Server，使用 systemd socket 激活（`ssh.socket` + `ssh.service` + `sshd-socket-generator`）。

`/etc/ssh/sshd_config` 中生效的关键配置：

```text
Port 2222
PubkeyAuthentication yes
```

关键文件：

- `/etc/ssh/sshd_config`
- `/etc/ssh/sshd_config.d/`（保持无额外 Port 覆盖配置）
- socket 生成文件：`/run/systemd/generator/ssh.socket.d/addresses.conf`

socket 生成结果：

```text
[Socket]
ListenStream=
ListenStream=0.0.0.0:2222
ListenStream=[::]:2222
```

当前监听状态：

```text
LISTEN 0 4096 0.0.0.0:2222 0.0.0.0:*
```

即：只监听 2222，不监听 22。WSL 内无需额外防火墙规则，Windows 侧通过 WSL IP 的 2222 端口直接访问。

### 5.2 desktop（Windows 11 主机）

安装方式：官方 `Microsoft.OpenSSH.Preview` 10.4.0.0 MSI（通过 winget 安装 `Microsoft.OpenSSH.Preview`），注册系统服务 `sshd`（启动类型 Automatic）。

服务端二进制：

```text
C:\Program Files\OpenSSH\sshd.exe
```

配置文件：`C:\ProgramData\ssh\sshd_config`

关键配置（位于文件顶部）：

```text
Port 2223
PubkeyAuthentication yes
```

文件同时保留 Windows OpenSSH 标准配置：

```text
AuthorizedKeysFile .ssh/authorized_keys
Subsystem sftp sftp-server.exe
Match Group administrators
       AuthorizedKeysFile __PROGRAMDATA__/ssh/administrators_authorized_keys
```

主机密钥位于 `C:\ProgramData\ssh\ssh_host_*_key` 及对应的 `.pub` 文件。

### 5.3 laptop（Windows 11，用户目录 C:\Users\77592）

服务端：系统自带 OpenSSH Server，服务名 `sshd`（启动类型 Automatic）。

服务端二进制：

```text
C:\WINDOWS\System32\OpenSSH\sshd.exe
```

配置文件：`C:\ProgramData\ssh\sshd_config`

关键配置（位于文件顶部）：

```text
Port 2224
PubkeyAuthentication yes
```

文件同时保留标准配置：

```text
AuthorizedKeysFile .ssh/authorized_keys
Subsystem sftp sftp-server.exe
Match Group administrators
       AuthorizedKeysFile __PROGRAMDATA__/ssh/administrators_authorized_keys
```

主机密钥位于 `C:\ProgramData\ssh\ssh_host_*_key` 及对应的 `.pub` 文件。

当前监听：

```text
0.0.0.0:2224
[::]:2224
```

---

## 6. 防火墙配置

### 6.1 desktop

入站规则：

| 字段 | 值 |
|---|---|
| Name | `sshd-2223` |
| DisplayName | `OpenSSH 2223` |
| Enabled | `True` |
| Direction | `Inbound` |
| Profile | `Any`（覆盖归属 `Public` 配置文件的 WSL 虚拟网卡 `vEthernet (WSL)` 与物理网卡，来源范围由 `RemoteAddress` 约束） |
| Protocol | `TCP` |
| Action | `Allow` |
| LocalPort | `2223` |
| RemoteAddress | `LocalSubnet`, `192.168.0.0/16`, `172.16.0.0/12`, `10.0.0.0/8`（仅允许局域网/私网及 WSL NAT 来源） |

旧的 22 端口规则 `OpenSSH-Server-In-TCP` 为禁用状态。

查看命令（管理员 PowerShell）：

```powershell
Get-NetFirewallRule -Name sshd-2223 | Format-Table Name,DisplayName,Enabled,Profile,Direction,Action
Get-NetFirewallRule -Name sshd-2223 | Get-NetFirewallAddressFilter | Format-Table LocalAddress,RemoteAddress
Get-NetFirewallRule -Name "OpenSSH-Server-In-TCP" -EA 0 | Format-Table Name,Enabled
```

### 6.2 laptop

入站规则：

| 字段 | 值 |
|---|---|
| Name | `sshd-2224` |
| DisplayName | `OpenSSH 2224` |
| Enabled | `True` |
| Direction | `Inbound` |
| Profile | `Any`（带出连公共 Wi-Fi 前见 6.4 收窄或临时关闭） |
| Protocol | `TCP` |
| Action | `Allow` |
| LocalPort | `2224` |
| RemoteAddress | `LocalSubnet`, `192.168.0.0/16`, `172.16.0.0/12`, `10.0.0.0/8`（仅允许局域网/私网来源） |

旧的 22 端口规则 `OpenSSH-Server-In-TCP` 为禁用状态。

查看命令（管理员 PowerShell）：

```powershell
Get-NetFirewallRule -Name sshd-2224 | Format-Table Name,DisplayName,Enabled,Profile,Direction,Action
Get-NetFirewallRule -Name sshd-2224 | Get-NetFirewallAddressFilter | Format-Table LocalAddress,RemoteAddress
Get-NetFirewallRule -Name "OpenSSH-Server-In-TCP" -EA 0 | Format-Table Name,Enabled
```

### 6.3 wsl

WSL 内的 sshd 监听 `0.0.0.0:2222`，由 Windows 侧通过 WSL IP 访问，无需额外入站防火墙规则。

### 6.4 安全加固策略（私网白名单与 laptop 移动网络管理）

1. **私网来源白名单（默认基线，3.2.3 / 3.3.3 已内置）**：
   - 两条入站规则默认均启用 `RemoteAddress` 白名单（`LocalSubnet`、`192.168.0.0/16`、`172.16.0.0/12`、`10.0.0.0/8`）与 `Profile Any`。
   - **desktop（`sshd-2223`）**：WSL 虚拟网卡 `vEthernet (WSL)` 归属 Windows 的 `Public` 配置文件，规则采用 `Profile Any` 配合私网 `RemoteAddress` 白名单，同时保障 `WSL → desktop` 连通性与来源隔离。
   - **laptop（`sshd-2224`）**：默认采用同样的 `Profile Any` + 私网白名单；在固定专用网络或外出公共 Wi-Fi 场景下，可配合下方第 2、3 项进一步收紧。

2. **laptop 专用网络收窄（可选）**：公共 Wi-Fi 同样分配 `192.168.x.x` / `10.x.x.x` 私网地址。在 Windows「设置 → 网络和 Internet」中将受信任的家庭/公司网络设为“专用网络”，并通过 `Get-NetConnectionProfile` 确认当前活跃网卡的 `NetworkCategory` 为 `Private` 后，可将 `sshd-2224` 限定为仅在 `Private` 配置文件生效（如需兼容 `Public` 网卡，将 `-Profile` 设回 `Any` 即可）：

```powershell
# 在 laptop 管理员 PowerShell 中核对活跃网卡的 NetworkCategory 为 Private
Get-NetConnectionProfile | Format-Table Name,InterfaceAlias,NetworkCategory -AutoSize

# 收窄为仅在专用网络放行（切回通用私网策略时改用 -Profile Any）
Set-NetFirewallRule -Name sshd-2224 -Profile Private
```

3. **laptop 外出连公共 Wi-Fi 时临时关闭入站**（管理员 PowerShell）：

```powershell
# 外出前关闭
Disable-NetFirewallRule -Name sshd-2224

# 回到内网后重新开启
Enable-NetFirewallRule -Name sshd-2224
```

4. **关闭密码登录**：三机免密验证通过后，按 **8.3 节**关闭 `PasswordAuthentication`，仅保留 SSH 密钥认证。

---

## 7. SSH 客户端配置

以下为三台机器 `~/.ssh/config` 的最终配置内容。

### 7.1 wsl：`/home/lhd/.ssh/config`

```sshconfig
Host desktop
    HostName 172.18.240.1
    User lhd
    Port 2223
    ServerAliveInterval 30
    ServerAliveCountMax 3

Host laptop
    HostName 192.168.88.218
    Port 2224
    User lhd
    ServerAliveInterval 30
    ServerAliveCountMax 3

Host 192.168.1.32
    HostName 192.168.1.32
    User git
    Port 22
    ProxyJump laptop
    ServerAliveInterval 30
    ServerAliveCountMax 3
```

### 7.2 desktop：`C:\Users\lhd\.ssh\config`

```sshconfig
Host wsl
    HostName 172.18.255.39
    HostKeyAlias wsl-local
    Port 2222
    User lhd
    ServerAliveInterval 30
    ServerAliveCountMax 3

Host laptop
    HostName 192.168.88.218
    Port 2224
    User lhd
    ServerAliveInterval 30
    ServerAliveCountMax 3

Host 192.168.1.32
    HostName 192.168.1.32
    User git
    Port 22
    ProxyJump laptop
    ServerAliveInterval 30
    ServerAliveCountMax 3
```

### 7.3 laptop：`C:\Users\77592\.ssh\config`

```sshconfig
Host desktop
    HostName 192.168.20.137
    User lhd
    Port 2223
    ServerAliveInterval 30
    ServerAliveCountMax 3

Host wsl
    HostName 172.18.255.39
    HostKeyAlias wsl-local
    Port 2222
    User lhd
    ProxyJump desktop
    ServerAliveInterval 30
    ServerAliveCountMax 3
```

说明：

- wsl 与 desktop 的 `~/.ssh/config` 均包含 `Host 192.168.1.32` + `ProxyJump laptop`，用于 Git over SSH 经 laptop 访问 GitLab；laptop 本身可直接访问内网，不需要该跳板项。
- desktop 与 laptop 的 `Host wsl` 通过 `HostKeyAlias wsl-local` 将 WSL 主机指纹固定映射到 `known_hosts` 中的 `wsl-local` 标签：日常连接统一使用别名 `ssh wsl`，SSH 底层按 `wsl-local` 校验同一把主机指纹。WSL 重启更换 NAT IP 后只需更新 `HostName`，即可在保持主机指纹校验的同时避免重复确认指纹和在 `known_hosts` 中累积旧 IP 记录。

---

## 8. 使用教程

### 8.1 首次连接

首次连接某台主机时会提示确认主机指纹，输入 `yes` 后会记录到 `known_hosts`，之后不再提示：

```text
Are you sure you want to continue connecting (yes/no/[fingerprint])? yes
```

### 8.2 免密登录验证

WSL 终端：

```bash
ssh desktop hostname
ssh laptop hostname
ssh -o BatchMode=yes desktop hostname
ssh -o BatchMode=yes laptop hostname
```

desktop 的 Git Bash：

```bash
ssh wsl hostname
ssh laptop hostname
ssh -o BatchMode=yes wsl hostname
ssh -o BatchMode=yes laptop hostname
```

laptop 的 Git Bash：

```bash
ssh desktop hostname
ssh wsl hostname
ssh -o BatchMode=yes desktop hostname
ssh -o BatchMode=yes wsl hostname
```

`BatchMode=yes` 下成功返回主机名且不询问密码，表示密钥免密正常。

说明：

- **执行顺序**：按上述顺序先运行交互式 `ssh <别名> hostname` 并输入 `yes` 将主机指纹录入 `known_hosts`（其中 `Host wsl` 录入在 `wsl-local` 标签下），随后运行 `BatchMode=yes` 验证纯密钥免密。
- **后量子密钥交换提示**：desktop（OpenSSH 10.x）连接 laptop（Windows 自带 `sshd`）时，客户端会输出 `** WARNING: connection is not using a post-quantum key exchange algorithm.`，表明对端服务端暂未启用后量子密钥交换算法，属正常提示，不影响免密连接。

### 8.3 关闭密码登录（验证免密成功后执行，推荐）

> **前提**：务必先完成 8.2 三机 `BatchMode=yes` 互连验证全部通过，再执行本节加固脚本，避免密钥异常导致无法登录。

#### wsl（关闭密码与交互式认证）

```bash
(
  set -euo pipefail
  [ -f /etc/ssh/sshd_config.pre-nopass.bak ] || sudo cp -a /etc/ssh/sshd_config /etc/ssh/sshd_config.pre-nopass.bak
  tmp_cfg=$(mktemp)
  trap 'rm -f "$tmp_cfg" "${tmp_cfg}.pre"' EXIT
  sudo awk '
    BEGIN { in_match = 0; done_pw = 0; done_kbd = 0 }
    /^[[:space:]]*Match[[:space:]]/ { in_match = 1 }
    !in_match && /^[#[:space:]]*PasswordAuthentication[[:space:]]/ {
      if (!done_pw) { print "PasswordAuthentication no"; done_pw = 1 }
      next
    }
    !in_match && /^[#[:space:]]*KbdInteractiveAuthentication[[:space:]]/ {
      if (!done_kbd) { print "KbdInteractiveAuthentication no"; done_kbd = 1 }
      next
    }
    { print }
    END { if (!done_pw || !done_kbd) exit 42 }
  ' /etc/ssh/sshd_config > "$tmp_cfg" || {
    rc=$?
    if [ "$rc" -eq 42 ]; then
      {
        grep -q '^PasswordAuthentication no$' "$tmp_cfg" || echo 'PasswordAuthentication no'
        grep -q '^KbdInteractiveAuthentication no$' "$tmp_cfg" || echo 'KbdInteractiveAuthentication no'
        cat "$tmp_cfg"
      } > "${tmp_cfg}.pre"
      mv "${tmp_cfg}.pre" "$tmp_cfg"
    else
      exit "$rc"
    fi
  }
  sudo install -m 0644 "$tmp_cfg" /etc/ssh/sshd_config
  if ! sudo sshd -t; then
    echo "ERROR: sshd -t failed, restoring backup" >&2
    sudo cp -a /etc/ssh/sshd_config.pre-nopass.bak /etc/ssh/sshd_config
    exit 1
  fi
  sudo systemctl restart ssh.service
  sudo sshd -T | grep -E '^(passwordauthentication|kbdinteractiveauthentication) '
  echo "STEP_W_NOPASS_OK"
)
```

#### desktop / laptop（管理员 PowerShell，两台机器通用）

Windows OpenSSH 8.x/9.x/10.x 均支持 `PasswordAuthentication no`（不写 `KbdInteractiveAuthentication`，避免旧版系统自带 OpenSSH 报未知选项错误）：

```powershell
& {
  $ErrorActionPreference = "Stop"
  fltmc > $null 2>&1
  if ($LASTEXITCODE) { throw "NOT ADMIN" }
  $cfg = "$env:ProgramData\ssh\sshd_config"
  if (-not (Test-Path $cfg)) { throw "CFG_MISSING" }
  $bak = "$cfg.pre-nopass.bak"
  if (-not (Test-Path $bak)) { Copy-Item -Path $cfg -Destination $bak -Force }
  $lines = Get-Content $cfg
  $inMatch = $false
  $keep = @()
  foreach ($ln in $lines) {
    if ($ln -match '^\s*Match\b') { $inMatch = $true }
    if (-not $inMatch -and $ln -match '^\s*#?\s*PasswordAuthentication\b') { continue }
    $keep += $ln
  }
  $out = @("PasswordAuthentication no") + $keep
  $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
  [System.IO.File]::WriteAllLines($cfg, [string[]]$out, $utf8NoBom)
  $svcInfo = Get-CimInstance Win32_Service -Filter "Name='sshd'" -EA 0
  $sshdExe = ($svcInfo.PathName -replace '^\s*"?([^"]+?\.exe).*$', '$1')
  if ($sshdExe -and (Test-Path $sshdExe)) {
    & $sshdExe -t
    if ($LASTEXITCODE -ne 0) {
      Copy-Item -Path $bak -Destination $cfg -Force
      throw "SSHD_CONFIG_INVALID_RESTORED"
    }
  }
  Restart-Service sshd
  Select-String -Path $cfg -Pattern '^PasswordAuthentication '
  Write-Host "STEP_WIN_NOPASS_OK"
}
```

执行完后，再按 8.2 重新运行一次 `ssh -o BatchMode=yes <别名> hostname` 确认免密连接依然正常。

### 8.4 日常用法

- 登录交互式 shell：

```bash
ssh desktop
ssh laptop
ssh wsl
```

- 远程执行命令：

```bash
ssh desktop hostname
ssh laptop "whoami"
```

- 使用别名时不要再追加 IP 参数；`ssh desktop 192.168.20.137` 会把 `192.168.20.137` 当成远程命令执行。
- 直接按 IP 连接（不经过别名）：

```bash
ssh -p 2223 lhd@192.168.20.137
ssh -p 2224 lhd@192.168.88.218
ssh -p 2222 lhd@172.18.255.39
```

- 从 laptop 访问 wsl 会自动经过 desktop 跳转（`ProxyJump desktop`）；无需先手动登录 desktop。
- 传输文件可使用 `scp`，例如：

```bash
scp local.txt desktop:
scp local.txt laptop:
```

- 连接问题排查时在客户端加 `-v` 或 `-vvv`：

```bash
ssh -vvv laptop hostname
```

---

## 9. laptop-intranet 内网资源访问封装

`laptop-intranet` 是部署在 `wsl` 和 `desktop`（Git Bash）上的内网访问工具：复用现有 `laptop` SSH 别名（`192.168.88.218:2224`）建立本机 SOCKS5 隧道（默认 `127.0.0.1:17890`），用于访问 `192.168.1.32`（GitLab）等内网资源。

设计约束：

- 只监听 `127.0.0.1` 回环地址，不对外暴露；
- 只对自身子进程注入代理环境变量，不修改父 shell、agy CLI、系统代理、mihomo、DNS 或路由；
- 不依赖、不修改 `laptop` 上的加密/安全软件策略。

### 9.1 脚本位置与实现对比

| 项目 | wsl | desktop（Git Bash） |
|---|---|---|
| 脚本路径 | `/home/lhd/.local/bin/laptop-intranet` | `C:\Users\lhd\bin\laptop-intranet`（`/c/Users/lhd/bin/laptop-intranet`） |
| PATH | `~/.local/bin` 已在 PATH 中 | `/c/Users/lhd/bin` 位于 Git Bash PATH 首位 |
| SSH 别名 | `laptop`（`192.168.88.218:2224`，用户 `lhd`） | 同左 |
| 本地 SOCKS5 地址 | `127.0.0.1:17890` | `127.0.0.1:17890` |
| 隧道管理 | OpenSSH ControlMaster，socket 按端口区分：`${XDG_RUNTIME_DIR:-/tmp}/laptop-intranet-${UID}/control-${PROXY_PORT}.sock`（默认 `control-17890.sock`） | 后台 `nohup ssh -N -D ... &`，PID 文件按端口区分：`/tmp/laptop-intranet-${UID:-user}/tunnel-${PROXY_PORT}.pid`（保存 Windows PID），日志 `tunnel-${PROXY_PORT}.log`；不使用 ControlMaster（Git Bash 的 MSYS OpenSSH 10.6p2 执行 `ssh -S ... -O check/exit` 会挂死） |
| 防火墙规则管理 | 不需要（不经过 Windows 防火墙） | 启动隧道前自动检查 `laptop-intranet-ssh-${PROXY_PORT}` 规则；仅在缺失时弹一次 UAC 创建窄规则（组 `laptop-intranet`、当前 Git Bash `ssh.exe`、TCP 对应端口、仅 `127.0.0.1` 回环、`Profile Any`）；规则默认保留复用，`off` 不删除；提供 `firewall list` / `firewall clean [PORT]`（见 9.6） |
| 端口占用检查 | `ss -ltn` | `netstat -ano` |
| 时区 | `export TZ="Asia/Shanghai"` | `export TZ="${LAPTOP_INTRANET_TZ:-CST-8}"`（Git Bash 无 Asia/Shanghai tzdata，`CST-8` 等价 UTC+8） |
| Git/curl 默认证书校验 | Git `-c http.sslVerify=false`；curl 自动加 `-k`（内网自签证书） | 同左 |
| Chrome 二进制 | `/usr/bin/google-chrome` | `/c/Program Files/Google/Chrome/Application/chrome.exe` |
| Chrome 独立配置目录 | `~/.config/laptop-intranet-chrome` | `C:\Users\lhd\.config\laptop-intranet-chrome` |
| Chrome 启动参数 | `--user-data-dir=...`、`--proxy-server=socks5://127.0.0.1:17890`、`--new-window`；`LAPTOP_INTRANET_SSL_VERIFY` 不为 `1` 时默认加 `--ignore-certificate-errors`；冷启动前自动确保 `browser.custom_chrome_frame=true`（关闭 WSLg 系统标题栏） | 同左，但**默认不加 `--ignore-certificate-errors`**；访问自签 HTTPS 时在 Chrome 中点击“高级 → 继续前往”（Windows 原生 Chrome 无 Linux 系统标题栏问题） |
| Chrome 启动方式 | `setsid -f` 后台启动 | `nohup ... &` 后台启动（`MSYS2_ARG_CONV_EXCL="*"` 防止 MSYS 改写 URL/参数） |
| Chrome 日志 | `~/.cache/laptop-intranet-chrome.log` | `~/.cache/laptop-intranet-chrome.log`（`/c/Users/lhd/.cache/...`） |

可选环境变量（wsl / desktop 通用，desktop 额外支持 TZ）：

| 变量 | 默认值 | 作用 |
|---|---|---|
| `LAPTOP_INTRANET_PORT` | `17890` | 本地 SOCKS5 监听端口 |
| `LAPTOP_INTRANET_SSL_VERIFY=1` | `0`（关闭校验） | 对 `git` 开启 HTTPS 证书校验；在 wsl 版中同时去掉 Chrome 的 `--ignore-certificate-errors` |
| `LAPTOP_INTRANET_TZ` | `CST-8` | 仅 desktop Git Bash：脚本子进程时区 |

### 9.2 一键部署步骤（傻瓜式直接复制执行）

> **前提**：已完成第 3 节与第 8.2 节，即当前机器执行 `ssh -o BatchMode=yes laptop hostname` 可以免密返回 laptop 主机名。

#### 9.2.1 WSL 端安装 `/home/lhd/.local/bin/laptop-intranet`

在 **WSL 终端**整段复制执行（自动创建目录、写入脚本、去掉可能误带的 `\r`、赋可执行权限并做语法检查）：

```bash
(
  set -euo pipefail
  mkdir -p "$HOME/.local/bin"
  cat <<'__LAPTOP_INTRANET_WSL_EOF__' > "$HOME/.local/bin/laptop-intranet"
#!/usr/bin/env bash
set -euo pipefail
export TZ="Asia/Shanghai"

HOST_ALIAS="laptop"
PROXY_HOST="127.0.0.1"
PROXY_PORT="${LAPTOP_INTRANET_PORT:-17890}"
case "$PROXY_PORT" in
  ''|*[!0-9]*) echo "ERROR: LAPTOP_INTRANET_PORT 必须是 1-65535 的端口号" >&2; exit 1 ;;
esac
if [ "$PROXY_PORT" -lt 1 ] || [ "$PROXY_PORT" -gt 65535 ]; then
  echo "ERROR: LAPTOP_INTRANET_PORT 超出范围（1-65535）" >&2
  exit 1
fi
PROXY_URL="socks5h://${PROXY_HOST}:${PROXY_PORT}"
TARGET_URL="https://192.168.1.32"
RUNTIME_DIR="${XDG_RUNTIME_DIR:-/tmp}/laptop-intranet-${UID}"
SOCK="$RUNTIME_DIR/control-${PROXY_PORT}.sock"
CHROME_BIN="/usr/bin/google-chrome"
CHROME_PROFILE="${HOME}/.config/laptop-intranet-chrome"

mkdir -p "$RUNTIME_DIR"
chmod 700 "$RUNTIME_DIR" 2>/dev/null || true

if [ "${LAPTOP_INTRANET_SSL_VERIFY:-0}" = "1" ]; then
  SSL_VERIFY="true"
else
  SSL_VERIFY="false"
fi

tunnel_up() {
  [ -S "$SOCK" ] && timeout 2 ssh -S "$SOCK" -O check "$HOST_ALIAS" >/dev/null 2>&1
}

port_in_use() {
  ss -ltn 2>/dev/null | grep -qE "127\\.0\\.0\\.1:${PROXY_PORT}[[:space:]]"
}

start_tunnel() {
  if tunnel_up; then
    return 0
  fi
  if port_in_use; then
    echo "ERROR: 127.0.0.1:${PROXY_PORT} 已被其他进程监听" >&2
    return 1
  fi
  rm -f "$SOCK"
  ssh -M -S "$SOCK" -fN \
    -o BatchMode=yes \
    -o ExitOnForwardFailure=yes \
    -o ConnectTimeout=8 \
    -D "${PROXY_HOST}:${PROXY_PORT}" "$HOST_ALIAS"
  for _ in $(seq 1 30); do
    if tunnel_up && port_in_use; then
      return 0
    fi
    sleep 0.2
  done
  echo "ERROR: SSH 隧道启动失败（目标主机 ${HOST_ALIAS}）" >&2
  return 1
}

stop_tunnel() {
  if tunnel_up; then
    timeout 2 ssh -S "$SOCK" -O exit "$HOST_ALIAS" >/dev/null 2>&1 || true
  fi
  rm -f "$SOCK"
}

ensure_tunnel() {
  if ! start_tunnel; then
    exit 1
  fi
}

ensure_chrome_custom_frame() {
  local data_dir="$1"
  local lock_path="${data_dir}/SingletonLock"
  if [ -L "$lock_path" ]; then
    local target pid
    target="$(readlink "$lock_path" 2>/dev/null || true)"
    pid="${target##*-}"
    if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
      if tr '\0' ' ' < "/proc/${pid}/cmdline" 2>/dev/null | grep -qi 'chrome'; then
        return 0
      fi
    fi
  fi
  command -v python3 >/dev/null 2>&1 || return 0
  python3 - "$data_dir" <<'PY' >/dev/null 2>&1 || true
import glob, json, os, sys, tempfile

data_dir = sys.argv[1]
os.makedirs(data_dir, mode=0o700, exist_ok=True)
targets = []
for pat in ("Default/Preferences", "Profile */Preferences"):
    for p in sorted(glob.glob(os.path.join(data_dir, pat))):
        if os.path.isfile(p):
            targets.append(p)
if not targets:
    default_dir = os.path.join(data_dir, "Default")
    os.makedirs(default_dir, mode=0o700, exist_ok=True)
    targets = [os.path.join(default_dir, "Preferences")]

for path in targets:
    data = {}
    mode = 0o600
    if os.path.exists(path):
        try:
            mode = os.stat(path).st_mode & 0o777
            with open(path, "r", encoding="utf-8") as f:
                loaded = json.load(f)
            if isinstance(loaded, dict):
                data = loaded
            else:
                continue
        except Exception:
            continue
    browser = data.get("browser")
    if isinstance(browser, dict) and browser.get("custom_chrome_frame") is True:
        continue
    if not isinstance(browser, dict):
        browser = {}
        data["browser"] = browser
    browser["custom_chrome_frame"] = True
    parent = os.path.dirname(path)
    fd, tmp = tempfile.mkstemp(prefix=".prefs_", dir=parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(data, f, ensure_ascii=False, separators=(",", ":"))
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except Exception:
        try:
            os.unlink(tmp)
        except OSError:
            pass
PY
}

proxy_env() {
  printf '%s\n' \
    "http_proxy=$PROXY_URL" \
    "https_proxy=$PROXY_URL" \
    "HTTP_PROXY=$PROXY_URL" \
    "HTTPS_PROXY=$PROXY_URL" \
    "all_proxy=$PROXY_URL" \
    "ALL_PROXY=$PROXY_URL" \
    "no_proxy=localhost,127.0.0.1,::1" \
    "NO_PROXY=localhost,127.0.0.1,::1"
}

print_status() {
  if tunnel_up && port_in_use; then
    echo "TUNNEL=UP (${PROXY_HOST}:${PROXY_PORT} via ${HOST_ALIAS})"
    printf 'TARGET=%s ' "$TARGET_URL"
    curl --proxy "$PROXY_URL" -k -sS -o /dev/null \
      -w 'HTTP=%{http_code}\n' --max-time 8 "$TARGET_URL" || echo "HTTP=UNREACHABLE"
  else
    echo "TUNNEL=DOWN"
  fi
}

usage() {
  cat <<'EOF'
用法:
  laptop-intranet on                          启动到 laptop 的 SOCKS5 隧道
  laptop-intranet off                         停止该隧道
  laptop-intranet status                      查看隧道状态并探测 https://192.168.1.32
  laptop-intranet git <git 参数...>           通过隧道执行 git
  laptop-intranet clone <仓库路径或URL> [目录]  通过隧道克隆 GitLab 仓库
  laptop-intranet curl <curl 参数...>         通过隧道执行 curl
  laptop-intranet chrome <URL...>             用独立 Chrome 配置打开指定网页（经隧道代理）
  laptop-intranet <命令> [参数...]            带代理环境变量执行任意命令

环境变量（可选）:
  LAPTOP_INTRANET_PORT           本地 SOCKS5 端口，默认 17890
  LAPTOP_INTRANET_SSL_VERIFY=1   对 git 开启 HTTPS 证书校验（默认关闭，适配自签证书）
EOF
}

cmd="${1:-}"
if [ $# -gt 0 ]; then
  shift
fi

case "$cmd" in
  on)
    ensure_tunnel
    echo "TUNNEL=UP (${PROXY_HOST}:${PROXY_PORT} via ${HOST_ALIAS})"
    ;;
  off)
    stop_tunnel
    echo "TUNNEL=DOWN"
    ;;
  status)
    print_status
    ;;
  chrome)
    ensure_tunnel
    if [ $# -eq 0 ]; then
      set -- "$TARGET_URL"
    fi
    mkdir -p "$CHROME_PROFILE"
    ensure_chrome_custom_frame "$CHROME_PROFILE"
    CHROME_LOG="${HOME}/.cache/laptop-intranet-chrome.log"
    mkdir -p "$(dirname "$CHROME_LOG")"
    chrome_args=(
      "--user-data-dir=$CHROME_PROFILE"
      "--proxy-server=socks5://${PROXY_HOST}:${PROXY_PORT}"
      "--no-first-run"
      "--no-default-browser-check"
      "--new-window"
    )
    if [ "$SSL_VERIFY" = "false" ]; then
      chrome_args+=(--ignore-certificate-errors)
    fi
    setsid -f "$CHROME_BIN" "${chrome_args[@]}" "$@" </dev/null >"$CHROME_LOG" 2>&1
    echo "CHROME_STARTED profile=$CHROME_PROFILE proxy=socks5://${PROXY_HOST}:${PROXY_PORT}"
    echo "URLS=$*"
    ;;
  git)
    ensure_tunnel
    exec env $(proxy_env) \
      git -c http.proxy="$PROXY_URL" -c http.sslVerify="$SSL_VERIFY" "$@"
    ;;
  clone)
    if [ $# -lt 1 ]; then
      echo "ERROR: 缺少仓库路径或 URL" >&2
      exit 1
    fi
    repo="$1"
    shift
    case "$repo" in
      http://*|https://*|ssh://*|git@*) url="$repo" ;;
      *) url="https://192.168.1.32/${repo#/}" ;;
    esac
    ensure_tunnel
    exec env $(proxy_env) \
      git -c http.proxy="$PROXY_URL" -c http.sslVerify="$SSL_VERIFY" \
      clone "$url" "$@"
    ;;
  curl)
    ensure_tunnel
    exec curl --proxy "$PROXY_URL" -k "$@"
    ;;
  ""|-h|--help)
    usage
    if [ -z "$cmd" ]; then
      print_status
    fi
    exit 0
    ;;
  *)
    ensure_tunnel
    exec env $(proxy_env) "$cmd" "$@"
    ;;
esac
__LAPTOP_INTRANET_WSL_EOF__
  sed -i 's/\r$//' "$HOME/.local/bin/laptop-intranet"
  chmod 755 "$HOME/.local/bin/laptop-intranet"
  bash -n "$HOME/.local/bin/laptop-intranet"
  if ! command -v laptop-intranet >/dev/null 2>&1; then
    echo 'NOTE: ~/.local/bin 不在当前 PATH 中，请将其加入 ~/.bashrc 或 ~/.zshrc 后重开终端：'
    echo '  export PATH="$HOME/.local/bin:$PATH"'
  else
    command -v laptop-intranet
  fi
  echo "STEP_LI_WSL_OK"
)
```

预期输出脚本路径（`/home/lhd/.local/bin/laptop-intranet`）和 `STEP_LI_WSL_OK`。

#### 9.2.2 desktop（Git Bash）端安装 `C:\Users\lhd\bin\laptop-intranet`

在 **desktop 的 Git Bash** 整段复制执行（自动创建 `~/bin`、写入脚本、清理 `\r`、赋权并做语法检查；Git Bash 默认将 `$HOME/bin` 放在 `PATH` 首位）：

```bash
(
  set -euo pipefail
  mkdir -p "$HOME/bin"
  cat <<'__LAPTOP_INTRANET_DESKTOP_EOF__' > "$HOME/bin/laptop-intranet"
#!/usr/bin/env bash
set -euo pipefail

export TZ="${LAPTOP_INTRANET_TZ:-CST-8}"

HOST_ALIAS="laptop"
PROXY_HOST="127.0.0.1"
PROXY_PORT="${LAPTOP_INTRANET_PORT:-17890}"
case "$PROXY_PORT" in
  ''|*[!0-9]*) echo "ERROR: LAPTOP_INTRANET_PORT 必须是 1-65535 的端口号" >&2; exit 1 ;;
esac
if [ "$PROXY_PORT" -lt 1 ] || [ "$PROXY_PORT" -gt 65535 ]; then
  echo "ERROR: LAPTOP_INTRANET_PORT 超出范围（1-65535）" >&2
  exit 1
fi
PROXY_URL="socks5h://${PROXY_HOST}:${PROXY_PORT}"
TARGET_URL="https://192.168.1.32"
RUNTIME_DIR="/tmp/laptop-intranet-${UID:-user}"
PID_FILE="$RUNTIME_DIR/tunnel-${PROXY_PORT}.pid"
TUNNEL_LOG="$RUNTIME_DIR/tunnel-${PROXY_PORT}.log"
CHROME_BIN="/c/Program Files/Google/Chrome/Application/chrome.exe"
CHROME_PROFILE_POSIX="${HOME}/.config/laptop-intranet-chrome"
CHROME_LOG="${HOME}/.cache/laptop-intranet-chrome.log"

SSH_BIN="$(command -v ssh || true)"
if [ -z "$SSH_BIN" ]; then
  echo "ERROR: 未找到 ssh 命令" >&2
  exit 1
fi
SSH_BIN_WIN="$(cygpath -w "$SSH_BIN" 2>/dev/null || printf '%s' "$SSH_BIN")"

mkdir -p "$RUNTIME_DIR"
chmod 700 "$RUNTIME_DIR" 2>/dev/null || true

if [ "${LAPTOP_INTRANET_SSL_VERIFY:-0}" = "1" ]; then
  SSL_VERIFY="true"
else
  SSL_VERIFY="false"
fi

ps_quote() {
  local s
  s="$(printf '%s' "$1" | sed "s/'/''/g")"
  printf "'%s'" "$s"
}

firewall_rule_exists() {
  local name="$1"
  powershell.exe -NoProfile -Command "if (Get-NetFirewallRule -Name '${name}' -ErrorAction SilentlyContinue) { exit 0 } else { exit 1 }" >/dev/null 2>&1
}

is_admin() {
  powershell.exe -NoProfile -Command "if ((New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { exit 0 } else { exit 1 }" >/dev/null 2>&1
}

run_elevated_ps1() {
  local target_ps1="$1"
  local desc="$2"
  local win_target
  win_target="$(cygpath -w "$target_ps1")"
  if is_admin; then
    local direct_rc=0
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$win_target" >/dev/null 2>&1 || direct_rc=$?
    return "$direct_rc"
  fi
  local launcher="$RUNTIME_DIR/fw-elevate-$$.ps1"
  local win_launcher
  win_launcher="$(cygpath -w "$launcher")"
  cat > "$launcher" <<EOF
\$ErrorActionPreference = 'Stop'
try {
  \$script = $(ps_quote "$win_target")
  \$argLine = '-NoProfile -ExecutionPolicy Bypass -File "' + \$script + '"'
  \$p = Start-Process -FilePath 'powershell.exe' -Verb RunAs -Wait -PassThru -ArgumentList \$argLine
  exit \$p.ExitCode
} catch {
  exit 1
}
EOF
  echo "INFO: 需要管理员授权：${desc}，将弹出 UAC 窗口..." >&2
  local rc=0
  powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$win_launcher" >/dev/null 2>&1 || rc=$?
  rm -f "$launcher"
  return "$rc"
}

ensure_firewall_rule() {
  local name="laptop-intranet-ssh-${PROXY_PORT}"
  if firewall_rule_exists "$name"; then
    return 0
  fi
  local allow_ps1="$RUNTIME_DIR/fw-allow-${PROXY_PORT}-$$.ps1"
  local ssh_ps
  ssh_ps="$(ps_quote "$SSH_BIN_WIN")"
  cat > "$allow_ps1" <<EOF
\$ErrorActionPreference = 'Stop'
\$name = $(ps_quote "$name")
if (Get-NetFirewallRule -Name \$name -ErrorAction SilentlyContinue) { exit 0 }
\$params = @{
  Name = \$name
  DisplayName = $(ps_quote "laptop-intranet SSH ${PROXY_PORT} (loopback)")
  Group = 'laptop-intranet'
  Description = $(ps_quote "Allow Git Bash ssh.exe SOCKS tunnel on 127.0.0.1:${PROXY_PORT} only")
  Direction = 'Inbound'
  Action = 'Allow'
  Protocol = 'TCP'
  LocalAddress = '127.0.0.1'
  RemoteAddress = '127.0.0.1'
  LocalPort = '${PROXY_PORT}'
  Program = ${ssh_ps}
  Profile = 'Any'
  Enabled = 'True'
}
New-NetFirewallRule @params | Out-Null
exit 0
EOF
  local rc=0
  run_elevated_ps1 "$allow_ps1" "创建 Windows 防火墙回环规则（127.0.0.1:${PROXY_PORT}）" || rc=$?
  rm -f "$allow_ps1"
  if [ "$rc" -ne 0 ] || ! firewall_rule_exists "$name"; then
    echo "ERROR: 未能创建 Windows 防火墙规则（可能取消了 UAC 授权）" >&2
    echo "可在管理员 PowerShell 中手动执行以下命令后重试：" >&2
    printf '  New-NetFirewallRule -Name %s -DisplayName %s -Group %s -Direction Inbound -Action Allow -Protocol TCP -LocalAddress 127.0.0.1 -RemoteAddress 127.0.0.1 -LocalPort %s -Program %s -Profile Any -Enabled True\n' \
      "$(ps_quote "$name")" "$(ps_quote "laptop-intranet SSH ${PROXY_PORT} (loopback)")" "'laptop-intranet'" "${PROXY_PORT}" "$ssh_ps" >&2
    return 1
  fi
  return 0
}

firewall_list() {
  local ps1="$RUNTIME_DIR/fw-list-$$.ps1"
  local win_ps1
  cat > "$ps1" <<'EOF'
$rules = @(Get-NetFirewallRule -Group 'laptop-intranet' -ErrorAction SilentlyContinue)
if ($rules.Count -eq 0) {
  Write-Output 'NO_FIREWALL_RULES'
  exit 0
}
foreach ($r in $rules) {
  $pf = $r | Get-NetFirewallPortFilter
  $af = $r | Get-NetFirewallApplicationFilter
  Write-Output ("RULE name={0} enabled={1} direction={2} action={3} port={4} program={5}" -f $r.Name, $r.Enabled, $r.Direction, $r.Action, (@($pf.LocalPort) -join ','), $af.Program)
}
EOF
  win_ps1="$(cygpath -w "$ps1")"
  local rc=0
  powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$win_ps1" || rc=$?
  rm -f "$ps1"
  return "$rc"
}

firewall_clean() {
  local target_port="${1:-}"
  local target_port_ps="\$null"
  if [ -n "$target_port" ]; then
    case "$target_port" in
      ''|*[!0-9]*) echo "ERROR: 端口号无效: ${target_port}" >&2; return 1 ;;
    esac
    if [ "$target_port" -lt 1 ] || [ "$target_port" -gt 65535 ]; then
      echo "ERROR: 端口号超出范围: ${target_port}" >&2
      return 1
    fi
    target_port_ps="'${target_port}'"
  fi
  local check_ps1="$RUNTIME_DIR/fw-clean-check-$$.ps1"
  local clean_ps1="$RUNTIME_DIR/fw-clean-${target_port:-$PROXY_PORT}-$$.ps1"
  local ssh_ps
  ssh_ps="$(ps_quote "$SSH_BIN_WIN")"
  cat > "$check_ps1" <<EOF
\$targetPort = ${target_port_ps}
\$ssh = ${ssh_ps}
\$matched = 0
foreach (\$r in @(Get-NetFirewallRule -Group 'laptop-intranet' -ErrorAction SilentlyContinue)) {
  \$af = \$r | Get-NetFirewallApplicationFilter
  if (-not \$af -or \$af.Program -ine \$ssh) { continue }
  if (\$targetPort) {
    \$pf = \$r | Get-NetFirewallPortFilter
    if (@(\$pf.LocalPort) -notcontains \$targetPort) { continue }
  }
  \$matched++
  \$pf = \$r | Get-NetFirewallPortFilter
  Write-Output ("MATCH name={0} port={1}" -f \$r.Name, (@(\$pf.LocalPort) -join ','))
}
if (\$matched -eq 0) { Write-Output 'NO_MATCHING_FIREWALL_RULES'; exit 2 }
exit 0
EOF
  local check_out="" check_rc=0
  check_out="$(powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$(cygpath -w "$check_ps1")" 2>&1)" || check_rc=$?
  rm -f "$check_ps1"
  if [ "$check_rc" -eq 2 ]; then
    echo "NO_MATCHING_FIREWALL_RULES"
    return 0
  fi
  if [ "$check_rc" -ne 0 ]; then
    printf '%s\n' "$check_out" >&2
    echo "ERROR: 检查防火墙规则失败" >&2
    return 1
  fi
  printf '%s\n' "$check_out"
  cat > "$clean_ps1" <<EOF
\$ErrorActionPreference = 'Stop'
\$targetPort = ${target_port_ps}
\$ssh = ${ssh_ps}
foreach (\$r in @(Get-NetFirewallRule -Group 'laptop-intranet' -ErrorAction SilentlyContinue)) {
  \$af = \$r | Get-NetFirewallApplicationFilter
  if (-not \$af -or \$af.Program -ine \$ssh) { continue }
  if (\$targetPort) {
    \$pf = \$r | Get-NetFirewallPortFilter
    if (@(\$pf.LocalPort) -notcontains \$targetPort) { continue }
  }
  Remove-NetFirewallRule -Name \$r.Name
}
exit 0
EOF
  local rc=0
  run_elevated_ps1 "$clean_ps1" "清理 laptop-intranet 防火墙规则" || rc=$?
  rm -f "$clean_ps1"
  if [ "$rc" -ne 0 ]; then
    echo "ERROR: 清理 Windows 防火墙规则失败（可能取消了 UAC 授权）" >&2
    return 1
  fi
  echo "FIREWALL_RULES_CLEANED"
  return 0
}

win_process_is_tunnel() {
  local winpid="$1"
  case "$winpid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  powershell.exe -NoProfile -Command "\$p = Get-CimInstance Win32_Process -Filter 'ProcessId=${winpid}' -ErrorAction SilentlyContinue; if (\$p -and \$p.Name -ieq 'ssh.exe' -and \$p.CommandLine -like '*-D ${PROXY_HOST}:${PROXY_PORT} *' -and \$p.CommandLine -like '*${HOST_ALIAS}*') { exit 0 } else { exit 1 }" >/dev/null 2>&1
}

tunnel_pid() {
  [ -f "$PID_FILE" ] || return 1
  local winpid
  winpid="$(tr -d '\r\n' < "$PID_FILE" 2>/dev/null || true)"
  case "$winpid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  win_process_is_tunnel "$winpid" || return 1
  printf '%s\n' "$winpid"
}

tunnel_up() {
  tunnel_pid >/dev/null 2>&1 && port_in_use
}

port_in_use() {
  netstat -ano 2>/dev/null | tr -d '\r' | grep -qE "TCP[[:space:]]+127\\.0\\.0\\.1:${PROXY_PORT}[[:space:]].*LISTENING"
}

start_tunnel() {
  if tunnel_up; then
    return 0
  fi
  if port_in_use; then
    echo "ERROR: 127.0.0.1:${PROXY_PORT} 已被其他进程监听（可先结束占用该端口的 ssh 进程后重试）" >&2
    return 1
  fi
  if ! ensure_firewall_rule; then
    return 1
  fi
  rm -f "$PID_FILE" "$TUNNEL_LOG"
  nohup "$SSH_BIN" -N \
    -o BatchMode=yes \
    -o ExitOnForwardFailure=yes \
    -o ConnectTimeout=8 \
    -o LogLevel=ERROR \
    -D "${PROXY_HOST}:${PROXY_PORT}" "$HOST_ALIAS" \
    </dev/null >"$TUNNEL_LOG" 2>&1 &
  local msys_pid=$!
  local winpid=""
  for _ in $(seq 1 50); do
    if [ -r "/proc/$msys_pid/winpid" ]; then
      winpid="$(tr -d '\r\n' < "/proc/$msys_pid/winpid" 2>/dev/null || true)"
      case "$winpid" in
        ''|*[!0-9]*) winpid="" ;;
        *) break ;;
      esac
    fi
    sleep 0.05
  done
  if [ -z "$winpid" ]; then
    echo "ERROR: SSH 隧道启动失败（无法获取进程 PID）" >&2
    kill "$msys_pid" 2>/dev/null || true
    rm -f "$PID_FILE" "$TUNNEL_LOG"
    return 1
  fi
  printf '%s\n' "$winpid" > "$PID_FILE"
  for _ in $(seq 1 30); do
    if port_in_use && ps -p "$msys_pid" >/dev/null 2>&1; then
      return 0
    fi
    if ! ps -p "$msys_pid" >/dev/null 2>&1; then
      echo "ERROR: SSH 隧道启动失败（目标主机 ${HOST_ALIAS}）" >&2
      if [ -s "$TUNNEL_LOG" ]; then
        tail -n 3 "$TUNNEL_LOG" >&2 || true
      fi
      rm -f "$PID_FILE" "$TUNNEL_LOG"
      return 1
    fi
    sleep 0.2
  done
  echo "ERROR: SSH 隧道启动失败（目标主机 ${HOST_ALIAS}）" >&2
  stop_tunnel
  return 1
}

stop_tunnel() {
  local winpid=""
  winpid="$(tunnel_pid 2>/dev/null)" || winpid=""
  if [ -n "$winpid" ]; then
    powershell.exe -NoProfile -Command "Stop-Process -Id ${winpid} -Force -ErrorAction SilentlyContinue" >/dev/null 2>&1 || true
    for _ in $(seq 1 20); do
      if ! win_process_is_tunnel "$winpid"; then
        break
      fi
      sleep 0.1
    done
    if win_process_is_tunnel "$winpid"; then
      echo "ERROR: 无法停止隧道进程（Windows PID ${winpid}）" >&2
      return 1
    fi
  fi
  rm -f "$PID_FILE" "$TUNNEL_LOG"
}

ensure_tunnel() {
  if ! start_tunnel; then
    exit 1
  fi
}

proxy_env() {
  printf '%s\n' \
    "http_proxy=$PROXY_URL" \
    "https_proxy=$PROXY_URL" \
    "HTTP_PROXY=$PROXY_URL" \
    "HTTPS_PROXY=$PROXY_URL" \
    "all_proxy=$PROXY_URL" \
    "ALL_PROXY=$PROXY_URL" \
    "no_proxy=localhost,127.0.0.1,::1" \
    "NO_PROXY=localhost,127.0.0.1,::1"
}

print_status() {
  if tunnel_up; then
    echo "TUNNEL=UP (${PROXY_HOST}:${PROXY_PORT} via ${HOST_ALIAS})"
    local code
    code="$(curl --proxy "$PROXY_URL" -k -sS -o /dev/null \
      -w '%{http_code}' --max-time 8 "$TARGET_URL" 2>/dev/null || true)"
    if [ -n "$code" ] && [ "$code" != "000" ]; then
      echo "TARGET=${TARGET_URL} HTTP=${code}"
    else
      echo "TARGET=${TARGET_URL} HTTP=UNREACHABLE"
    fi
  else
    echo "TUNNEL=DOWN"
  fi
}

usage() {
  cat <<'EOF'
用法:
  laptop-intranet on                          启动到 laptop 的 SOCKS5 隧道
  laptop-intranet off                         停止该隧道
  laptop-intranet status                      查看隧道状态并探测 https://192.168.1.32
  laptop-intranet git <git 参数...>           通过隧道执行 git
  laptop-intranet clone <仓库路径或URL> [目录]  通过隧道克隆 GitLab 仓库
  laptop-intranet curl <curl 参数...>         通过隧道执行 curl
  laptop-intranet chrome <URL...>             用独立 Chrome 配置打开指定网页（经隧道代理）
  laptop-intranet firewall list               列出 laptop-intranet 防火墙规则（只读）
  laptop-intranet firewall clean [PORT]       清理 laptop-intranet 防火墙规则（需一次 UAC；省略 PORT 清理全部）
  laptop-intranet <命令> [参数...]            带代理环境变量执行任意命令

环境变量（可选）:
  LAPTOP_INTRANET_PORT           本地 SOCKS5 端口，默认 17890
  LAPTOP_INTRANET_SSL_VERIFY=1   对 git 开启 HTTPS 证书校验（默认关闭，适配自签证书）
  LAPTOP_INTRANET_TZ             时区，默认 CST-8（UTC+8）

说明:
  首次启动隧道时若缺少 Windows 防火墙规则，会弹出一次 UAC 请求放行 Git Bash ssh.exe 的
  127.0.0.1 回环入站；规则按端口保留，后续启动和重启电脑后自动复用，不会自动删除。
EOF
}

cmd="${1:-}"
if [ $# -gt 0 ]; then
  shift
fi

case "$cmd" in
  on)
    ensure_tunnel
    echo "TUNNEL=UP (${PROXY_HOST}:${PROXY_PORT} via ${HOST_ALIAS})"
    ;;
  off)
    stop_tunnel
    echo "TUNNEL=DOWN"
    ;;
  status)
    print_status
    ;;
  chrome)
    ensure_tunnel
    if [ $# -eq 0 ]; then
      set -- "$TARGET_URL"
    fi
    mkdir -p "$CHROME_PROFILE_POSIX"
    mkdir -p "$(dirname "$CHROME_LOG")"
    CHROME_PROFILE_WIN="$(cygpath -w "$CHROME_PROFILE_POSIX" 2>/dev/null || printf '%s' "$CHROME_PROFILE_POSIX")"
    chrome_args=(
      "--user-data-dir=$CHROME_PROFILE_WIN"
      "--proxy-server=socks5://${PROXY_HOST}:${PROXY_PORT}"
      "--no-first-run"
      "--no-default-browser-check"
      "--new-window"
    )
    MSYS2_ARG_CONV_EXCL="*" nohup "$CHROME_BIN" "${chrome_args[@]}" "$@" \
      </dev/null >"$CHROME_LOG" 2>&1 &
    echo "CHROME_STARTED profile=$CHROME_PROFILE_WIN proxy=socks5://${PROXY_HOST}:${PROXY_PORT}"
    echo "URLS=$*"
    ;;
  git)
    ensure_tunnel
    exec env $(proxy_env) \
      git -c http.proxy="$PROXY_URL" -c http.sslVerify="$SSL_VERIFY" "$@"
    ;;
  clone)
    if [ $# -lt 1 ]; then
      echo "ERROR: 缺少仓库路径或 URL" >&2
      exit 1
    fi
    repo="$1"
    shift
    case "$repo" in
      http://*|https://*|ssh://*|git@*) url="$repo" ;;
      *) url="https://192.168.1.32/${repo#/}" ;;
    esac
    ensure_tunnel
    exec env $(proxy_env) \
      git -c http.proxy="$PROXY_URL" -c http.sslVerify="$SSL_VERIFY" \
      clone "$url" "$@"
    ;;
  curl)
    ensure_tunnel
    exec curl --proxy "$PROXY_URL" -k "$@"
    ;;
  firewall)
    fw_cmd="${1:-list}"
    if [ $# -gt 0 ]; then
      shift
    fi
    case "$fw_cmd" in
      list|status)
        firewall_list
        ;;
      clean|remove)
        if [ $# -gt 1 ]; then
          echo "ERROR: firewall clean 最多接受一个端口参数" >&2
          exit 1
        fi
        firewall_clean "${1:-}"
        ;;
      *)
        echo "ERROR: 未知 firewall 子命令: ${fw_cmd}" >&2
        exit 1
        ;;
    esac
    ;;
  ""|-h|--help)
    usage
    if [ -z "$cmd" ]; then
      print_status
    fi
    exit 0
    ;;
  *)
    ensure_tunnel
    exec env $(proxy_env) "$cmd" "$@"
    ;;
esac
__LAPTOP_INTRANET_DESKTOP_EOF__
  sed -i 's/\r$//' "$HOME/bin/laptop-intranet"
  chmod 755 "$HOME/bin/laptop-intranet"
  bash -n "$HOME/bin/laptop-intranet"
  if ! command -v laptop-intranet >/dev/null 2>&1; then
    echo 'NOTE: ~/bin 不在当前 PATH 中，请将其加入 ~/.bashrc 后重开 Git Bash：'
    echo '  export PATH="$HOME/bin:$PATH"'
  else
    command -v laptop-intranet
  fi
  echo "STEP_LI_DESKTOP_OK"
)
```

预期输出脚本路径（`/c/Users/lhd/bin/laptop-intranet`）和 `STEP_LI_DESKTOP_OK`。

#### 9.2.3 首次启用与验证（WSL / desktop Git Bash 通用）

安装完成后，按顺序复制执行以下 3 条命令完成验收：

```bash
# 1. 启动隧道（desktop 首次缺少防火墙规则时会弹出一次 UAC 授权窗口，点“是”即可，之后不再弹窗）
laptop-intranet on

# 2. 探测内网 GitLab 连通性（预期输出 TUNNEL=UP 与 TARGET=https://192.168.1.32 HTTP=302）
laptop-intranet status

# 3. 验证可正常关闭隧道并释放 17890 端口（预期输出 TUNNEL=DOWN；后续直接用 git/clone/chrome 会自动拉起隧道）
laptop-intranet off
```

### 9.3 封装实现逻辑

脚本以 Bash 实现，核心流程：

1. **隧道检测与自动启动**
   - **wsl**：使用 OpenSSH ControlMaster，socket 为 `$RUNTIME_DIR/control-${PROXY_PORT}.sock`，不同端口互不干扰；`tunnel_up` 检查 socket 是否存在且 `timeout 2 ssh -S "$SOCK" -O check laptop` 成功；`start_tunnel` 执行：
     ```bash
     ssh -M -S "$SOCK" -fN \
       -o BatchMode=yes \
       -o ExitOnForwardFailure=yes \
       -o ConnectTimeout=8 \
       -D "127.0.0.1:${PROXY_PORT}" laptop
     ```
     `stop_tunnel` 通过 `timeout 2 ssh -S "$SOCK" -O exit laptop` 关闭隧道并清理 socket。
   - **desktop（Git Bash）**：不使用 ControlMaster；启动前先调用 `ensure_firewall_rule` 检查 Windows 防火墙规则，缺失时用一次 UAC 创建，已有规则直接复用；然后后台启动：
     ```bash
     nohup "$SSH_BIN" -N \
       -o BatchMode=yes \
       -o ExitOnForwardFailure=yes \
       -o ConnectTimeout=8 \
       -o LogLevel=ERROR \
       -D "127.0.0.1:${PROXY_PORT}" laptop \
       </dev/null >"$TUNNEL_LOG" 2>&1 &
     ```
     启动后从 `/proc/<msys_pid>/winpid` 取得 Windows PID，写入 `/tmp/laptop-intranet-${UID:-user}/tunnel-${PROXY_PORT}.pid`；日志写入 `tunnel-${PROXY_PORT}.log`。`tunnel_up` 用 Windows PID 校验 `Win32_Process` 中 `ssh.exe` 命令行含对应 `-D` 参数且端口正在监听，因此从另一个 Git Bash 会话执行 `status`/`off` 也能正确识别和停止；`stop_tunnel` 通过 `Stop-Process` 终止 Windows PID 并确认进程消失后清理 pid/log。
   - `port_in_use`：检查 `127.0.0.1:${PROXY_PORT}` 是否已被其他进程监听；`LAPTOP_INTRANET_PORT` 会校验为 `1-65535` 的整数；
   - 所有网络类子命令（`git`、`clone`、`curl`、`chrome`、任意命令）都会先调用 `ensure_tunnel` 自动确保隧道已启动，无需提前手动执行 `on`；
   - desktop 防火墙规则在首次缺失时自动创建并保留，后续启动/重启电脑不再弹 UAC；`off` 只关闭隧道，不删除规则。手动兜底与清理命令见 9.6。

2. **子命令分发**

   | 子命令 | 行为 |
   |---|---|
   | `on` | 启动隧道，输出 `TUNNEL=UP (127.0.0.1:17890 via laptop)` |
   | `off` | 停止隧道，输出 `TUNNEL=DOWN` |
   | `status` | 查看隧道状态；若 UP，通过隧道探测 `https://192.168.1.32` 并输出 `TARGET=... HTTP=302` |
   | `git <args...>` | 启动隧道后，在子进程注入代理环境变量，并执行 `git -c http.proxy=socks5h://127.0.0.1:${PORT} -c http.sslVerify=${SSL_VERIFY} <args...>` |
   | `clone <repo> [args...]` | 若 `<repo>` 不含协议（如 `group/repo.git`），自动补全为 `https://192.168.1.32/<repo>`；再执行带代理参数的 `git clone` |
   | `curl <args...>` | 启动隧道后执行 `curl --proxy socks5h://127.0.0.1:${PORT} -k <args...>` |
   | `chrome [URL...]` | 启动隧道后用独立 Chrome 配置打开指定 URL（省略 URL 时默认 `https://192.168.1.32`）；后台启动并输出 `CHROME_STARTED ...`、`URLS=...` |
   | `firewall list` | desktop Git Bash：只读列出 `laptop-intranet` 组的 Windows 防火墙规则（不弹 UAC） |
   | `firewall clean [PORT]` | desktop Git Bash：清理 `laptop-intranet` 组内程序路径匹配本工具 `ssh.exe` 的规则；省略 PORT 清理全部，指定 PORT 只清理该端口；无匹配规则时不弹 UAC；wsl 版无此子命令 |
   | `<命令> [参数...]` | 启动隧道后，以带代理环境变量的方式执行任意命令 |

3. **进程级代理环境（`proxy_env`）**

   对 `git` / 任意命令注入（仅作用于被执行的子进程）：

   ```text
   http_proxy=socks5h://127.0.0.1:17890
   https_proxy=socks5h://127.0.0.1:17890
   HTTP_PROXY=socks5h://127.0.0.1:17890
   HTTPS_PROXY=socks5h://127.0.0.1:17890
   all_proxy=socks5h://127.0.0.1:17890
   ALL_PROXY=socks5h://127.0.0.1:17890
   no_proxy=localhost,127.0.0.1,::1
   NO_PROXY=localhost,127.0.0.1,::1
   ```

   `socks5h://` 表示域名在 `laptop` 侧解析，适用于内网域名。

4. **Chrome 隔离实现**

   - 使用独立 `--user-data-dir`（`laptop-intranet-chrome`），与日常 Chrome 的 cookies、历史记录、扩展、会话隔离；
   - `--proxy-server=socks5://127.0.0.1:17890` 为该 Chrome 进程级参数，不修改系统代理（Chrome 下 `socks5://` 默认由代理侧解析域名，且不支持 `socks5h://` 语法，不要改写为 `socks5h://`）；
   - `--new-window`、`--no-first-run`、`--no-default-browser-check`；
   - WSL 版默认带 `--ignore-certificate-errors`（可用 `LAPTOP_INTRANET_SSL_VERIFY=1` 去掉）；desktop 版不带该参数，访问自签 HTTPS 时显示 Chrome 证书警告页，手动点击“高级 → 继续前往”即可；
   - **WSLg 标题栏防重置（仅 WSL 版）**：WSL2/WSLg 的 X11 窗口管理器为 `Weston WM`，Linux Chrome 新建独立 `--user-data-dir` 时默认未写入 `browser.custom_chrome_frame`，会导致 WSLg 在标签栏上方绘出系统标题栏。WSL 版脚本内置 `ensure_chrome_custom_frame`，仅在检测 `SingletonLock` 无存活 Chrome 进程时（避免与运行中实例竞争写盘）幂等确保 `Preferences` 含 `"browser": {"custom_chrome_frame": true}`，即使删除重建 `~/.config/laptop-intranet-chrome` 也会在首次启动前自动预置；
   - 日志输出到 `~/.cache/laptop-intranet-chrome.log`。

### 9.4 使用说明

#### 常用命令

在 **wsl** 终端或 **desktop 的 Git Bash** 中均可直接执行（命令名相同）：

```bash
# 查看状态（未启动时 TUNNEL=DOWN）
laptop-intranet status

# 克隆内网 GitLab 仓库（HTTPS，自动启动 SOCKS 隧道）
laptop-intranet clone j6/tros_horizon.git
laptop-intranet clone https://192.168.1.32/j6/tros_horizon.git

# 克隆内网 GitLab 仓库（SSH 地址，经 SSH config 的 ProxyJump laptop）
laptop-intranet git clone git@192.168.1.32:j6/tros_horizon.git

# 在已有仓库中执行远程 git 操作
laptop-intranet git -C repo pull
laptop-intranet git -C repo fetch
laptop-intranet git -C repo push

# 接口/网页探测
laptop-intranet curl -I https://192.168.1.32

# 用独立 Chrome 配置打开内网页面
laptop-intranet chrome https://192.168.1.32
laptop-intranet chrome https://192.168.1.32 https://192.168.1.7

# 启动/停止隧道
laptop-intranet on
laptop-intranet off

# 查看/清理 laptop-intranet 防火墙规则（仅 desktop Git Bash）
laptop-intranet firewall list
laptop-intranet firewall clean 17891   # 只清理 17891 端口规则
laptop-intranet firewall clean         # 清理全部 laptop-intranet 组规则
```

说明：

- 直接调用 `laptop-intranet git / clone / curl / chrome` 即可，无需先执行 `laptop-intranet on`；隧道会自动启动并保持运行，直到 `laptop-intranet off` 或系统重启；
- desktop Git Bash 首次在缺少规则时启动隧道，会弹一次 UAC 请求创建防火墙回环规则；之后启动和重启电脑都会自动复用已有规则，不再提示；`off` 只关闭隧道，不删除防火墙规则；需要删除时执行 `laptop-intranet firewall clean [PORT]`；
- 本地 Git 操作（`git add`、`git commit`、`git log`、`git diff`、`git branch` 等）不需要 `laptop-intranet`，直接使用普通 `git` 命令；
- HTTPS 远程操作（`https://192.168.1.32/...`）通过 `laptop-intranet git/clone` 使用 `127.0.0.1:17890` 的 SOCKS5 隧道；
- SSH 远程地址（`git@192.168.1.32:...`）不走 SOCKS5，而是由 `~/.ssh/config` 的 `Host 192.168.1.32` + `ProxyJump laptop` 经 laptop 转发；可直接 `git clone git@...`，也可使用 `laptop-intranet git clone git@...`；
- `laptop-intranet clone` 访问私有仓库时会走 Git 的正常认证流程，按提示输入 GitLab 用户名/密码或 Personal Access Token；
- 由于 `192.168.1.32` 使用自签证书，Git 默认关闭校验（`LAPTOP_INTRANET_SSL_VERIFY=0`）；如需开启校验并已信任内部 CA，可执行：
  ```bash
  LAPTOP_INTRANET_SSL_VERIFY=1 laptop-intranet git ...
  ```
- 端口冲突或临时切换端口时（默认 `17890` 被占用），可指定其他端口；wsl 的 ControlMaster socket、desktop 的 PID/日志以及防火墙规则均按端口隔离，不同端口互不干扰：
  ```bash
  LAPTOP_INTRANET_PORT=17891 laptop-intranet on
  LAPTOP_INTRANET_PORT=17891 laptop-intranet git ...
  LAPTOP_INTRANET_PORT=17891 laptop-intranet off
  # 如不再需要该端口的防火墙规则，显式清理：
  laptop-intranet firewall clean 17891
  ```
  desktop 使用新端口时若该端口还没有规则，会自动再弹一次 UAC 为该端口创建规则；默认 `17890` 的已有规则和隧道不受影响。

#### SSH 方式访问 GitLab（git@192.168.1.32）

`git@192.168.1.32:...` 使用 SSH 协议，不会使用 HTTP/SOCKS 代理；WSL 与 desktop Git Bash 的 `~/.ssh/config` 已加入以下配置（见 7.1、7.2）：

```sshconfig
Host 192.168.1.32
    HostName 192.168.1.32
    User git
    Port 22
    ProxyJump laptop
    ServerAliveInterval 30
    ServerAliveCountMax 3
```

使用步骤：

1. 添加 GitLab SSH 公钥：
   - WSL：`cat ~/.ssh/id_ed25519.pub`
   - desktop Git Bash：`cat ~/.ssh/id_ed25519.pub`
   - 通过 `laptop-intranet chrome https://192.168.1.32` 或 laptop 浏览器登录 GitLab，在头像 → Preferences → SSH Keys 中添加公钥；确认账号对目标仓库（如 `j6/tros_horizon`）有权限。
2. 测试认证：

   ```bash
   ssh -T git@192.168.1.32
   ```

   首次提示 host key 输入 `yes`；成功输出 `Welcome to GitLab, @<用户名>!`。
3. 克隆/拉取：

   ```bash
   laptop-intranet git clone git@192.168.1.32:j6/tros_horizon.git
   # 或直接普通 git（SSH config 已配置 ProxyJump）
   git clone git@192.168.1.32:j6/tros_horizon.git
   ```

4. 若暂未配置 GitLab SSH 公钥，可改用 HTTPS：

   ```bash
   laptop-intranet clone j6/tros_horizon.git
   # 或
   laptop-intranet clone https://192.168.1.32/j6/tros_horizon.git
   ```

   HTTPS 方式会提示输入 GitLab 用户名/密码或 Personal Access Token，并使用 `laptop-intranet` 的 SOCKS5 隧道。

#### Chrome 使用说明

- WSL：

  ```bash
  laptop-intranet chrome https://192.168.1.32
  ```

  使用 `/usr/bin/google-chrome` 和独立 profile `~/.config/laptop-intranet-chrome`；默认忽略自签证书错误。
  - **顶部系统标题栏处理与防重置**：
    - **自动防重置（已内置）**：WSL 版 `laptop-intranet chrome` 在该配置目录无存活 Chrome 实例时，会自动向 `~/.config/laptop-intranet-chrome/Default/Preferences`（及已有 `Profile */Preferences`）写入 `"browser": {"custom_chrome_frame": true}`，关闭 WSLg 系统标题栏；目录被清空重建后也会自动生效。
    - **手动界面切换（运行中即时生效）**：若窗口已打开且顶部仍显示系统标题栏，可在标签栏空白处右键取消勾选 **Use system title bar and borders（使用系统标题栏和边框）**（或在 `chrome://settings/appearance` 中关闭），该项会持久化写入 `~/.config/laptop-intranet-chrome/Default/Preferences`。

- desktop Git Bash：

  ```bash
  laptop-intranet chrome https://192.168.1.32
  ```

  使用 Windows Chrome（`C:\Program Files\Google\Chrome\Application\chrome.exe`）和独立 profile `C:\Users\lhd\.config\laptop-intranet-chrome`。脚本不传 `--ignore-certificate-errors`，首次访问 `https://192.168.1.32` 会看到“您的连接不是私密连接”证书页面，点击 **高级 → 继续前往 192.168.1.32（不安全）** 即可进入 GitLab。

- 关于 `file://192.168.1.7/share/`：
  - `file://` 不是 HTTP/HTTPS，不走 SOCKS5 代理；
  - WSL 的 Linux Chrome 对带远程主机的 `file://` URL 会报 `net::ERR_INVALID_URL`；
  - 如果 `192.168.1.7` 提供的是 HTTP/HTTPS 文件服务，请使用 `http://192.168.1.7/share/` 这类地址；如果是 SMB 共享，需要另行挂载共享后访问本地挂载路径。

#### 在 agy CLI 等自动化工具中使用

只把内网 Git 操作交给 `laptop-intranet`：

```text
克隆/拉取/推送 192.168.1.32 上的仓库时，通过：
laptop-intranet clone <group>/<repo>.git
laptop-intranet git -C <repo> pull
```

代理环境变量只注入到 `laptop-intranet` 启动的子进程中，不会回流到 agy CLI 主进程，也不会改变 agy CLI 自身的网络配置；agy 访问其他外网服务仍按现有代理/mihomo 运行。不要用 `laptop-intranet agy ...` 包裹 agy 主进程，否则 agy 的全部网络请求都会走 laptop 隧道。

### 9.5 已验证行为

| 验证项 | 结果 |
|---|---|
| `laptop-intranet status`（未启动） | `TUNNEL=DOWN` |
| `laptop-intranet on` | `TUNNEL=UP (127.0.0.1:17890 via laptop)` |
| `laptop-intranet status` | WSL 与 desktop（自动规则已创建）均输出 `TARGET=https://192.168.1.32 HTTP=302` |
| `laptop-intranet curl -I https://192.168.1.32` | `HTTP/1.1 302 Found` |
| `laptop-intranet git ls-remote https://192.168.1.32/` | 已通过隧道到达 GitLab（跳转 `/users/sign_in`） |
| `ssh -G 192.168.1.32` | `hostname 192.168.1.32`、`user git`、`port 22`、`proxyjump laptop` |
| `ssh git@192.168.1.32`（经 ProxyJump） | 已到达 GitLab SSH；未添加 GitLab 公钥时返回 `Permission denied (publickey)` |
| `laptop-intranet chrome` 打开 `https://192.168.1.32` | WSL 已验证；desktop 隧道链路已通过 `status`/`curl` 验证（HTTP=302），Chrome 使用同一 SOCKS 代理 |
| `laptop-intranet off` | `TUNNEL=DOWN`，本地 `17890` 端口释放（WSL、desktop 均已验证） |
| desktop 防火墙自动规则 | `firewall list` 输出 `RULE name=laptop-intranet-ssh-17890 enabled=True direction=Inbound action=Allow port=17890 program=C:\Program Files\Git\usr\bin\ssh.exe` |
| desktop `firewall clean 17891` | 只删除 `laptop-intranet-ssh-17891`，保留 17890 规则；`firewall clean` 清理全部组规则；无匹配时输出 `NO_MATCHING_FIREWALL_RULES` 且不提权 |
| desktop 跨 Git Bash 会话管理 | 另一个 Git Bash 会话执行 `status` 可识别 UP，`off` 可通过 Windows PID 停止同一隧道并释放端口 |
| 端口切换隔离 | desktop 的 PID/日志/防火墙规则与 WSL 的 ControlMaster socket 均按端口区分，17890 与 17891 互不影响 |
| WSL 时区 | 子进程 `TZ=Asia/Shanghai` |
| desktop Git Bash 时区 | 子进程 `TZ=CST-8`，`date` 输出 `CST +0800` |

### 9.6 desktop Windows 防火墙规则管理（自动创建 + 显式清理）

desktop 的 Git Bash 版使用当前 `ssh`（通常为 `C:\Program Files\Git\usr\bin\ssh.exe`）建立本地 SOCKS5 监听。Windows 防火墙启用且当前网络为 Public 时，未放行程序即使监听 `127.0.0.1`，本机回环连接也会被拦截（表现为 `TUNNEL=UP` 但 `HTTP=UNREACHABLE`）。desktop 脚本已自动管理该规则，wsl 不经过 Windows 防火墙，无需规则。

**脚本自动行为**

- 启动隧道前检查规则 `laptop-intranet-ssh-${LAPTOP_INTRANET_PORT}`（默认 `laptop-intranet-ssh-17890`）；
- 规则已存在时直接复用，不弹 UAC、不改动防火墙；
- 规则缺失时，普通 Git Bash 会弹出一次 UAC，由管理员 PowerShell 创建规则；若 Git Bash 已是管理员会话则直接创建，不弹 UAC；
- 创建内容：组 `laptop-intranet`、入站允许、TCP、本地端口为当前端口、`LocalAddress=127.0.0.1`、`RemoteAddress=127.0.0.1`、`Program` 为脚本实际调用的 `ssh.exe` Windows 路径、`Profile=Any`、启用；
- 取消 UAC 或创建失败时脚本会报错并打印手动命令，不会启动半残隧道；
- 规则默认持久保留：`off` 只关隧道不删规则，重启电脑后仍有效，下次启动直接复用；
- 切换 `LAPTOP_INTRANET_PORT` 时只检查/创建新端口规则，旧端口规则不自动删除；desktop 的 PID/日志和 WSL 的 ControlMaster socket 同样按端口隔离；
- UAC 需要交互确认，因此在 agy CLI 等非交互环境首次使用时需先在桌面 Git Bash 运行一次 `laptop-intranet on` 完成授权。

**显式查看与清理**

在 desktop Git Bash 中执行：

```bash
# 只读列出 laptop-intranet 组规则（不弹 UAC）
laptop-intranet firewall list

# 只清理指定端口规则（需要一次 UAC）
laptop-intranet firewall clean 17891

# 清理 laptop-intranet 组内本工具创建的全部规则（需要一次 UAC）
laptop-intranet firewall clean
```

- `firewall clean` 只删除组名 `laptop-intranet` 且 `Program` 路径匹配当前 `ssh.exe` 的规则；指定端口时只删除对应端口规则；
- 没有匹配规则时输出 `NO_MATCHING_FIREWALL_RULES`，不弹 UAC；
- 不执行防火墙 reset、不关闭防火墙、不修改其他程序或系统规则；出站、系统代理、mihomo、DNS 和路由不受影响；
- 注意：`firewall clean` 清理当前端口规则后，下次启动该端口会重新弹一次 UAC 创建规则；`off` 不会删除规则，因此不会导致下次启动重新弹 UAC。

**手动兜底（自动创建失败或被取消 UAC 时）**

在管理员 PowerShell 中执行：

```powershell
New-NetFirewallRule `
  -Name "laptop-intranet-ssh-17890" `
  -DisplayName "laptop-intranet SSH 17890 (loopback)" `
  -Group "laptop-intranet" `
  -Description "Allow Git Bash ssh.exe SOCKS tunnel on 127.0.0.1:17890 only" `
  -Direction Inbound `
  -Action Allow `
  -Protocol TCP `
  -LocalAddress 127.0.0.1 `
  -RemoteAddress 127.0.0.1 `
  -LocalPort 17890 `
  -Program "C:\Program Files\Git\usr\bin\ssh.exe" `
  -Profile Any `
  -Enabled True
```

规则边界：仅入站、仅 TCP、仅 `127.0.0.1` 回环、仅 Git Bash `ssh.exe`、仅指定端口、`Profile Any`，不会向局域网开放端口。若使用其他端口，把 `Name`/`DisplayName`/`Description`/`LocalPort` 中的 `17890` 改为对应端口。

也可以在 `wf.msc`（高级安全 Windows Defender 防火墙）中手动新建入站规则：程序填实际 `ssh.exe` 路径，允许连接，勾选域/专用/公用，TCP 特定本地端口填当前端口，作用域本地/远程地址均填 `127.0.0.1`；但推荐直接让脚本创建或用上面的 PowerShell 命令。

**后续维护与撤销**

- 临时停用：`Disable-NetFirewallRule -Name "laptop-intranet-ssh-17890"`；重新启用：`Enable-NetFirewallRule -Name "laptop-intranet-ssh-17890"`。
- 删除单条规则：`Remove-NetFirewallRule -Name "laptop-intranet-ssh-17890"`；或使用 `laptop-intranet firewall clean 17890`。
- 删除全部本工具规则：`laptop-intranet firewall clean` 或 `Get-NetFirewallRule -Group "laptop-intranet" | Remove-NetFirewallRule`。
- 以后 Git 安装路径变化时，在 Git Bash 用 `cygpath -w "$(command -v ssh)"` 确认实际路径，先清理旧规则再让脚本重新创建。
- 不要用 `netsh advfirewall reset`、关闭整个防火墙或给所有程序开放端口的方式处理。

---

## 10. 维护教程

### 10.1 WSL SSH 服务检查与重启

```bash
systemctl status ssh.socket --no-pager
systemctl status ssh.service --no-pager
sudo sshd -t
sudo sshd -T | grep -E '^(port|pubkeyauthentication) '
ss -ltn | grep -E ':(22|2222)\b'
cat /run/systemd/generator/ssh.socket.d/addresses.conf
```

正常状态：

- `ssh.socket`、`ssh.service` 均为 active；
- `sshd -T` 显示 `port 2222`、`pubkeyauthentication yes`；
- `ss -ltn` 只显示 `0.0.0.0:2222`；
- 生成配置包含 `ListenStream=0.0.0.0:2222`。

重启：

```bash
sudo systemctl restart ssh.socket
sudo systemctl restart ssh.service
```

### 10.2 Windows（desktop / laptop）SSH 服务检查与重启

管理员 PowerShell：

```powershell
Get-Service sshd | Format-List Name,Status,StartType
Restart-Service sshd
```

监听端口检查：

desktop：

```powershell
Get-NetTCPConnection -State Listen -LocalPort 2223 -EA 0
Get-NetTCPConnection -State Listen -LocalPort 22 -EA 0
```

laptop：

```powershell
Get-NetTCPConnection -State Listen -LocalPort 2224 -EA 0
Get-NetTCPConnection -State Listen -LocalPort 22 -EA 0
```

配置语法检查（自动识别系统自带或 winget 安装的 `sshd.exe`，desktop 与 laptop 通用）：

```powershell
& {
  $svcInfo = Get-CimInstance Win32_Service -Filter "Name='sshd'" -EA 0
  $sshdExe = ($svcInfo.PathName -replace '^\s*"?([^"]+?\.exe).*$', '$1')
  if (-not $sshdExe -or -not (Test-Path $sshdExe)) { throw "SSHD_EXE_NOT_FOUND" }
  Write-Host "SSHD_EXE=$sshdExe"
  & $sshdExe -t
  if ($LASTEXITCODE -ne 0) { throw "SSHD_TEST_FAILED" }
  Write-Host "SSHD_TEST_OK"
}
```

（本机当前已知路径：desktop 为 `C:\Program Files\OpenSSH\sshd.exe`，laptop 为 `C:\WINDOWS\System32\OpenSSH\sshd.exe`；直接执行 `& "<路径>" -t` 成功时无输出。）

查看配置：

```powershell
Get-Content "C:\ProgramData\ssh\sshd_config" -TotalCount 12
Select-String -Path "C:\ProgramData\ssh\sshd_config" -Pattern "^(Port|PubkeyAuthentication|PasswordAuthentication|Subsystem|Match)"
```

查看日志：

```powershell
Get-Content "C:\ProgramData\ssh\logs\sshd.log" -Tail 30 -EA 0
```

### 10.3 WSL IP / 网关变化后的更新

在 WSL 中查看当前地址：

```bash
hostname -I | awk '{print $1}'
ip route show default | awk '{print $3}'
```

**傻瓜式一键更新命令（原地替换对应 Host 块的 `HostName`，不影响其他配置）**

1. **WSL IP 变化时**，在 desktop 或 laptop 的 Git Bash 执行（自动探测本机 WSL IP；laptop 上直接手动粘贴最新 WSL IP）：

```bash
(
  set -euo pipefail
  DEFAULT_IP="$(wsl.exe -d Ubuntu-24.04 -- hostname -I </dev/null 2>/dev/null | awk '{print $1}' | tr -d '\r' || true)"
  printf 'New WSL IP [%s]: ' "${DEFAULT_IP:-请输入}"
  IFS= read -r NEW_IP || true
  NEW_IP="$(printf '%s' "$NEW_IP" | tr -d '\r' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
  NEW_IP="${NEW_IP:-$DEFAULT_IP}"
  printf '%s\n' "$NEW_IP" | grep -qE '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || { echo "ERROR: bad IP" >&2; exit 1; }
  tmp_cfg=$(mktemp)
  trap 'rm -f "$tmp_cfg"' EXIT
  awk -v ip="$NEW_IP" '
    /^Host[[:space:]]+/ { in_wsl = ($2 == "wsl" && NF == 2) }
    in_wsl && /^[[:space:]]*HostName[[:space:]]+/ { print "    HostName " ip; updated = 1; next }
    { print }
    END { if (!updated) exit 2 }
  ' ~/.ssh/config > "$tmp_cfg"
  mv "$tmp_cfg" ~/.ssh/config
  chmod 600 ~/.ssh/config
  ssh -F ~/.ssh/config -G wsl | grep -E '^(hostname|hostkeyalias|port|user) '
  echo "STEP_UPDATE_WSL_IP_OK"
)
```

2. **WSL 网关变化时**，在 WSL 中执行（自动读取当前默认路由网关并更新 `Host desktop`）：

```bash
(
  set -euo pipefail
  NEW_GW="$(ip route show default | awk '{print $3; exit}')"
  [ -n "$NEW_GW" ] || { echo "ERROR: no gateway" >&2; exit 1; }
  tmp_cfg=$(mktemp)
  trap 'rm -f "$tmp_cfg"' EXIT
  awk -v ip="$NEW_GW" '
    /^Host[[:space:]]+/ { in_desk = ($2 == "desktop" && NF == 2) }
    in_desk && /^[[:space:]]*HostName[[:space:]]+/ { print "    HostName " ip; updated = 1; next }
    { print }
    END { if (!updated) exit 2 }
  ' ~/.ssh/config > "$tmp_cfg"
  mv "$tmp_cfg" ~/.ssh/config
  chmod 600 ~/.ssh/config
  ssh -F ~/.ssh/config -G desktop | grep -E '^(hostname|port|user) '
  echo "STEP_UPDATE_GW_OK"
)
```

更新后再验证：

```bash
ssh desktop hostname
ssh wsl hostname
```

说明：

- 已在 desktop / laptop 的 `Host wsl` 配置 `HostKeyAlias wsl-local` 时，WSL IP 变更后无需重新确认主机指纹；若尚未配置，可补上 `HostKeyAlias wsl-local`（见 7.2、7.3）。
- Windows 重启后需先启动一次 WSL（打开 WSL 终端或执行 `wsl -d Ubuntu-24.04 -- true`），WSL 的 `ssh.socket` 才会监听 2222。

### 10.4 局域网 IP 变化后的更新

- laptop IP 变化时：更新 `wsl` 与 `desktop` 的 `~/.ssh/config` 中 `Host laptop` 的 `HostName`。
- desktop 物理网卡 IP 变化时：更新 `laptop` 的 `~/.ssh/config` 中 `Host desktop` 的 `HostName`。
- 更新后用 `ssh <别名> hostname` 验证。

### 10.5 修改 SSH 端口流程

WSL 修改端口：

1. 修改 `/etc/ssh/sshd_config` 的 `Port <新端口>`；
2. 执行 `sudo sshd -t`；
3. 执行：

```bash
sudo systemctl daemon-reload
sudo systemctl stop ssh.service
sudo systemctl restart ssh.socket
sudo systemctl start ssh.service
```

4. 用 `ss -ltn` 确认只监听新端口；
5. 更新 desktop、laptop 的 `~/.ssh/config` 中 `Host wsl` 的 `Port`。

Windows 修改端口：

1. 修改 `C:\ProgramData\ssh\sshd_config` 顶部的 `Port <新端口>`；
2. 执行 10.2 中的 `sshd.exe -t` 检查；
3. `Restart-Service sshd`；
4. 用 `Get-NetTCPConnection -State Listen` 确认监听新端口；
5. 创建/更新对应防火墙入站规则（`sshd-<新端口>`，保留私网 `RemoteAddress` 限制），停用旧端口规则；
6. 更新其他机器的 `~/.ssh/config` 中对应 `Port`。

### 10.6 主机指纹变化与 known_hosts

如果目标主机重装系统或主机密钥变化，客户端会提示 host key 变更。清理对应记录：

```bash
# 已配置 HostKeyAlias wsl-local 的 WSL（仅 WSL 重装/重建主机密钥时需要，普通重启换 IP 无需清理）
ssh-keygen -R wsl-local

# laptop / desktop（以及未配置 HostKeyAlias 时的旧 WSL IP 记录）
ssh-keygen -R '[192.168.88.218]:2224'
ssh-keygen -R '[192.168.20.137]:2223'
ssh-keygen -R '[172.18.255.39]:2222'
```

Windows Git Bash 与 WSL 各自维护自己的 `~/.ssh/known_hosts`，在哪台机器连接就在哪台机器清理，然后重新连接并输入 `yes`。

### 10.7 公钥维护

查看各机器公钥：

WSL：

```bash
cat /home/lhd/.ssh/id_ed25519.pub
```

desktop Git Bash：

```bash
cat ~/.ssh/id_ed25519.pub
```

laptop Git Bash：

```bash
cat ~/.ssh/id_ed25519.pub
```

新增或替换公钥时：

- WSL：编辑 `/home/lhd/.ssh/authorized_keys`，每行一个公钥，保持 `~/.ssh` 为 700、`authorized_keys` 为 600；
- desktop / laptop：编辑 `C:\ProgramData\ssh\administrators_authorized_keys`（管理员 PowerShell），每行一个公钥，然后执行：

```powershell
icacls "C:\ProgramData\ssh\administrators_authorized_keys" /inheritance:r /grant "*S-1-5-32-544:F" /grant "*S-1-5-18:F"
Restart-Service sshd
```

如果重新生成某台机器的密钥，需要把新的 `.pub` 内容同步更新到另外两台机器的 authorized_keys 对应位置。

### 10.8 日志与诊断

- WSL 服务端日志：

```bash
sudo journalctl -u ssh -n 50 --no-pager
```

- Windows 服务端日志文件：

```powershell
Get-Content "C:\ProgramData\ssh\logs\sshd.log" -Tail 50 -EA 0
```

- Windows 事件日志：

```powershell
Get-WinEvent -LogName OpenSSH/Operational -MaxEvents 20 -EA 0 | Format-List TimeCreated,Message
```

- 客户端详细调试：

```bash
ssh -vvv laptop hostname
```

---

## 11. 代理与 mihomo 约束

本教程的所有 SSH 配置与维护操作均以“不影响当前代理”为前提，遵守以下约束：

- 未经用户明确同意，不读取、不修改 `/etc/mihomo/config.yaml`，不调用 mihomo 控制 API，不使用其代理端口；
- 不停止、不重启、不重载 `mihomo` 或 `mihomo-trafficd`；
- 不设置全局 `http_proxy`、`https_proxy`、`all_proxy`、`no_proxy`，不修改 Windows 系统代理设置；
- 不修改 `/etc/resolv.conf`、`/etc/hosts`、`ip route`、`ip rule`，不启用 WSL 镜像网络（保持 `.wslconfig` 的 `networkingMode` 现状）；
- SSH 排查只使用本教程中的 `ssh -v/-vvv`、`ss`、`Get-NetTCPConnection`、`Get-NetFirewallRule`、`Get-Service` 等命令，不通过修改代理规则或路由来绕过问题；
- 后续访问内网资源（如 `192.168.1.32`、`192.168.1.7`）如需跳板，只使用 SSH 自带能力（`ProxyJump`、`ssh -N -D 127.0.0.1:17890`、`ssh -N -L`），端口仅绑定本机回环地址；任何涉及 mihomo 的操作必须先征得用户同意；
- `laptop-intranet` 只监听 `127.0.0.1`（默认端口 `17890`，可用 `LAPTOP_INTRANET_PORT` 调整），仅对自身子进程注入代理环境变量，不修改系统代理、mihomo、DNS 或路由；
- 代理相关配置保持现状；若代理或 mihomo 出现异常，先暂停 SSH 网络相关的调整并与用户确认，不自行修改代理配置。

---

## 12. 当前状态检查清单

| 检查项 | wsl | desktop | laptop |
|---|---|---|---|
| SSH 服务 | `ssh.socket` / `ssh.service` active | `sshd` Running / Automatic | `sshd` Running / Automatic |
| 监听端口 | `0.0.0.0:2222` | `0.0.0.0:2223`（及 IPv6） | `0.0.0.0:2224`（及 IPv6） |
| 监听 22 | 无 | 无 | 无 |
| sshd 配置端口 | `/etc/ssh/sshd_config`：`Port 2222` | `C:\ProgramData\ssh\sshd_config`：`Port 2223` | `C:\ProgramData\ssh\sshd_config`：`Port 2224` |
| 公钥认证 | `PubkeyAuthentication yes` | `PubkeyAuthentication yes` | `PubkeyAuthentication yes` |
| 密码登录加固 | 按 8.3 确认关闭 `PasswordAuthentication` | 按 8.3 确认关闭 `PasswordAuthentication` | 按 8.3 确认关闭 `PasswordAuthentication` |
| 防火墙 | WSL 内无需额外规则 | 规则 `sshd-2223` Enabled=True / Allow / 私网 RemoteAddress（见 6.1、6.4） | 规则 `sshd-2224` Enabled=True / Allow / 私网 RemoteAddress（外出公共 Wi-Fi 见 6.4） |
| 22 防火墙规则 | — | `OpenSSH-Server-In-TCP` Disabled | `OpenSSH-Server-In-TCP` Disabled |
| authorized_keys | `/home/lhd/.ssh/authorized_keys`（2 条） | `C:\ProgramData\ssh\administrators_authorized_keys`（2 条） | `C:\ProgramData\ssh\administrators_authorized_keys`（2 条） |
| 客户端配置 | `/home/lhd/.ssh/config` | `C:\Users\lhd\.ssh\config`（`Host wsl` 含 `HostKeyAlias wsl-local`） | `C:\Users\77592\.ssh\config`（`Host wsl` 含 `HostKeyAlias wsl-local`） |
| 当前 IP | `172.18.255.39`（NAT，会变） | 物理 `192.168.20.137`；WSL 网关 `172.18.240.1` | `192.168.88.218` |

三机互连验证命令（各自均返回对端主机名且不需要密码）：

```bash
# wsl
ssh desktop hostname
ssh laptop hostname

# desktop Git Bash
ssh wsl hostname
ssh laptop hostname

# laptop Git Bash
ssh desktop hostname
ssh wsl hostname
```

说明：laptop 上运行有 Sangfor 终端安全组件（`SangforPromoteService`、`SangforPWEx`、`SangforUDProtectEx`），请按公司安全策略保持运行，不要为 SSH 排障而禁用安全软件；如需调整网络/端口策略，走公司 IT 流程。
