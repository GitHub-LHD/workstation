#!/usr/bin/env bash
# ==============================================================================
# wsl-mihomo-doctor
# WSL2/WSL3 (Ubuntu 24.04) Isolated mihomo Proxy & Anti-Leak Diagnostic Tool
#
# Target Architecture (Region- & App-Agnostic):
#   - Network Isolation: WSL NAT mode, autoProxy=false, dnsTunneling=false,
#     kernelCommandLine=ipv6.disable=1, /etc/wsl.conf [time] useWindowsTimezone=false
#   - Proxy Core: mihomo (TUN utun-wsl, Fake-IP DNS, HTTP 127.0.0.1:20809,
#     inbound local-http, proxy-provider local-nodes, proxy-group PROXY)
#   - Modular Nodes: /etc/mihomo/nodes.d/*.yaml -> /usr/local/bin/mihomo-build-nodes
#     -> /etc/mihomo/nodes.yaml -> proxy-group PROXY
#   - Browser & Tools: WSL Linux Chrome (/usr/local/bin/chrome + 4 managed policies),
#     isolated CLI shims (~/.local/mihomo-shims + /usr/local/bin/mihomo-run),
#     Beijing-time Git wrapper (~/.local/bin/git)
#
# Install:
#   sudo install -m 0755 wsl-mihomo-doctor.sh /usr/local/bin/wsl-mihomo-doctor
#
# Usage:
#   Run as your normal WSL user (NOT sudo) so ~/.zshrc, ~/.bashrc,
#   ~/.local/mihomo-shims, ~/.local/bin/git, and xdg-mime are inspected accurately.
# ==============================================================================

set -u

if [[ -z "${HOME:-}" ]]; then
  HOME="$(getent passwd "$(id -un 2>/dev/null)" 2>/dev/null | cut -d: -f6 || true)"
  HOME="${HOME:-/root}"
fi

# --- Configurable Parameters (override via env vars or CLI flags) ---
MIHOMO_DIR="${MIHOMO_DIR:-/etc/mihomo}"
MIHOMO_CONFIG="${MIHOMO_CONFIG:-${MIHOMO_DIR}/config.yaml}"
MIHOMO_NODES_FILE="${MIHOMO_NODES_FILE:-${MIHOMO_DIR}/nodes.yaml}"
MIHOMO_NODES_DIR="${MIHOMO_NODES_DIR:-${MIHOMO_DIR}/nodes.d}"
MIHOMO_BUILD_BIN="${MIHOMO_BUILD_BIN:-/usr/local/bin/mihomo-build-nodes}"
MIHOMO_BIN="${MIHOMO_BIN:-/usr/local/bin/mihomo}"
MIHOMO_SERVICE="${MIHOMO_SERVICE:-/etc/systemd/system/mihomo.service}"
MIHOMO_PROXY_HOST="${MIHOMO_PROXY_HOST:-127.0.0.1}"
MIHOMO_PROXY_PORT="${MIHOMO_PROXY_PORT:-20809}"
CTRL_HOST="${CTRL_HOST:-127.0.0.1}"
CTRL_PORT="${CTRL_PORT:-29090}"
API_SECRET="${API_SECRET:-}"
PROXY_GROUP_NAME="${PROXY_GROUP_NAME:-PROXY}"
PROXY_PROVIDER_NAME="${PROXY_PROVIDER_NAME:-local-nodes}"
HTTP_INBOUND_NAME="${HTTP_INBOUND_NAME:-local-http}"
PROXY_NODE_NAME="${PROXY_NODE_NAME:-}"
TUN_DEVICE="${TUN_DEVICE:-utun-wsl}"
CHROME_POLICY_DIR="${CHROME_POLICY_DIR:-/etc/opt/chrome/policies/managed}"
CHROME_LAUNCHER_BIN="${CHROME_LAUNCHER_BIN:-/usr/local/bin/chrome}"
MIHOMO_RUNNER_BIN="${MIHOMO_RUNNER_BIN:-/usr/local/bin/mihomo-run}"
SHIM_DIR="${SHIM_DIR:-$HOME/.local/mihomo-shims}"
CORE_SHIM_CLIS="${CORE_SHIM_CLIS:-claude codex agy grok}"
GIT_WRAPPER_BIN="${GIT_WRAPPER_BIN:-$HOME/.local/bin/git}"
EXPECTED_COUNTRY="${EXPECTED_COUNTRY:-}"
SKIP_NETWORK=0

# Separate counters: Phase A (Local Config/Static) vs Phase B (Live Network/Routing)
CFG_PASS=0; CFG_WARN=0; CFG_FAIL=0
NET_PASS=0; NET_WARN=0; NET_FAIL=0
INFO_CNT=0
CURRENT_PHASE="cfg"

CLEANUP_FILES=()
cleanup_tmp() {
  if [[ ${#CLEANUP_FILES[@]} -gt 0 ]]; then
    rm -f "${CLEANUP_FILES[@]}" 2>/dev/null || true
  fi
}
trap cleanup_tmp EXIT

# --- Colors ---
if [[ -t 1 ]]; then
  C_GREEN='\033[0;32m'
  C_YELLOW='\033[1;33m'
  C_RED='\033[0;31m'
  C_BLUE='\033[0;36m'
  C_BOLD='\033[1m'
  C_RESET='\033[0m'
else
  C_GREEN=''; C_YELLOW=''; C_RED=''; C_BLUE=''; C_BOLD=''; C_RESET=''
fi

usage() {
  cat <<'EOF'
Usage: wsl-mihomo-doctor [options]

Options:
  --config <path>       Path to mihomo config.yaml (default: /etc/mihomo/config.yaml)
  --proxy-port <port>   Local HTTP proxy port (default: 20809)
  --ctrl-port <port>    mihomo external-controller port (default: 29090)
  --secret <key>        mihomo controller API secret (auto-read from config.yaml if readable)
  --group <name>        mihomo proxy-group name (default: PROXY)
  --provider <name>     mihomo proxy-provider name (default: local-nodes)
  --inbound <name>      mihomo local HTTP inbound name (default: local-http)
  --node <name>         Override active node name (default: auto-detect from PROXY group)
  --shim-dir <path>     Isolated CLI proxy shim directory (default: ~/.local/mihomo-shims)
  --country <CC>        Pin expected exit country code (e.g. US, JP, SG; default: any non-CN)
  --offline             Skip live network/HTTP/DNS/API probes (local static checks only)
  -h, --help            Show this help message
EOF
}

need_arg() {
  local opt="$1"
  local argc="$2"
  local val="${3:-}"
  if [[ "$argc" -lt 2 || -z "$val" ]]; then
    echo "Option ${opt} requires a value." >&2
    usage >&2
    exit 2
  fi
  if [[ "$opt" != "--secret" && "$val" == --* ]]; then
    echo "Option ${opt} requires a value, got flag '${val}'." >&2
    usage >&2
    exit 2
  fi
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --config)
      need_arg "$1" "$#" "${2:-}"
      MIHOMO_CONFIG="$2"
      MIHOMO_DIR="$(dirname "$2")"
      MIHOMO_NODES_FILE="${MIHOMO_DIR}/nodes.yaml"
      MIHOMO_NODES_DIR="${MIHOMO_DIR}/nodes.d"
      shift 2
      ;;
    --proxy-port) need_arg "$1" "$#" "${2:-}"; MIHOMO_PROXY_PORT="$2"; shift 2 ;;
    --ctrl-port) need_arg "$1" "$#" "${2:-}"; CTRL_PORT="$2"; shift 2 ;;
    --secret) need_arg "$1" "$#" "${2:-}"; API_SECRET="$2"; shift 2 ;;
    --group) need_arg "$1" "$#" "${2:-}"; PROXY_GROUP_NAME="$2"; shift 2 ;;
    --provider) need_arg "$1" "$#" "${2:-}"; PROXY_PROVIDER_NAME="$2"; shift 2 ;;
    --inbound) need_arg "$1" "$#" "${2:-}"; HTTP_INBOUND_NAME="$2"; shift 2 ;;
    --node) need_arg "$1" "$#" "${2:-}"; PROXY_NODE_NAME="$2"; shift 2 ;;
    --shim-dir) need_arg "$1" "$#" "${2:-}"; SHIM_DIR="$2"; shift 2 ;;
    --country) need_arg "$1" "$#" "${2:-}"; EXPECTED_COUNTRY="${2^^}"; shift 2 ;;
    --offline) SKIP_NETWORK=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

MIHOMO_PROXY_URL="http://${MIHOMO_PROXY_HOST}:${MIHOMO_PROXY_PORT}"

USER_SHELL="${SHELL:-/bin/bash}"
if [[ "$USER_SHELL" == *"zsh"* ]]; then
  SHELL_NAME="zsh"
else
  SHELL_NAME="bash"
fi

section() {
  echo -e "\n${C_BOLD}=== $1 ===${C_RESET}"
}
pass() {
  if [[ "$CURRENT_PHASE" == "net" ]]; then NET_PASS=$((NET_PASS + 1)); else CFG_PASS=$((CFG_PASS + 1)); fi
  echo -e "${C_GREEN}[PASS]${C_RESET} $1"
}
warn() {
  if [[ "$CURRENT_PHASE" == "net" ]]; then NET_WARN=$((NET_WARN + 1)); else CFG_WARN=$((CFG_WARN + 1)); fi
  echo -e "${C_YELLOW}[WARN]${C_RESET} $1"
}
fail() {
  if [[ "$CURRENT_PHASE" == "net" ]]; then NET_FAIL=$((NET_FAIL + 1)); else CFG_FAIL=$((CFG_FAIL + 1)); fi
  echo -e "${C_RED}[FAIL]${C_RESET} $1"
}
info() {
  INFO_CNT=$((INFO_CNT + 1))
  echo -e "${C_BLUE}[INFO]${C_RESET} $1"
}

has_cmd() { command -v "$1" >/dev/null 2>&1; }

is_cn_mainland_tz() {
  case "${1:-}" in
    Asia/Shanghai|Asia/Chongqing|Asia/Harbin|Asia/Urumqi|PRC) return 0 ;;
    *) return 1 ;;
  esac
}

# Clean DIRECT curl probe (strips proxy env vars and bypasses all proxies)
direct_curl() {
  env -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY \
      -u http_proxy -u https_proxy -u all_proxy \
      curl --noproxy '*' "$@"
}

# Explicit local HTTP proxy curl probe
proxy_curl() {
  env -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY -u NO_PROXY \
      -u http_proxy -u https_proxy -u all_proxy -u no_proxy \
      curl --noproxy '' --proxy "$MIHOMO_PROXY_URL" "$@"
}

# Query mihomo external-controller REST API
mihomo_api() {
  local path="$1"
  local timeout="${2:-6}"
  if [[ -n "$API_SECRET" ]]; then
    direct_curl -s --max-time "$timeout" \
      -H "Authorization: Bearer ${API_SECRET}" \
      "http://${CTRL_HOST}:${CTRL_PORT}${path}" 2>/dev/null || true
  else
    direct_curl -s --max-time "$timeout" \
      "http://${CTRL_HOST}:${CTRL_PORT}${path}" 2>/dev/null || true
  fi
}

# Remove a directory entry from a colon-delimited PATH string safely
strip_dir_from_path() {
  local path_val="$1"
  local target_dir="${2%/}"
  printf '%s' "$path_val" | awk -v RS=':' -v ORS=':' -v d="$target_dir" -v d2="${target_dir}/" '
    $0 != "" && $0 != d && $0 != d2 { print }
  ' | sed 's/:$//'
}

# Verify shell RC file configures PATH (mihomo-shims), BROWSER, and TZ (region-agnostic)
check_shell_rc() {
  local rc_file="$1"
  local label="$2"
  local expected_tz="$3"
  local shim_base
  shim_base="$(basename "$SHIM_DIR")"

  if [[ ! -f "$rc_file" ]]; then
    warn "${label} (${rc_file}) does not exist (configure both ~/.zshrc and ~/.bashrc)"
    return
  fi

  if grep -qE "^[[:space:]]*(export[[:space:]]+)?PATH=.*${shim_base}" "$rc_file"; then
    pass "${label} (${rc_file}) prepends ${SHIM_DIR} to PATH"
  else
    warn "${label} (${rc_file}) does not prepend ${SHIM_DIR} to PATH"
  fi

  if grep -qE '^[[:space:]]*export[[:space:]]+BROWSER=.*google-chrome' "$rc_file"; then
    pass "${label} (${rc_file}) exports BROWSER=/usr/bin/google-chrome"
  else
    warn "${label} (${rc_file}) missing 'export BROWSER=\"/usr/bin/google-chrome\"'"
  fi

  local rc_tz
  rc_tz="$(sed -nE 's/^[[:space:]]*export[[:space:]]+TZ=["'\'']?([^"'\''#[:space:]]+)["'\'']?.*$/\1/p' "$rc_file" | tail -n1)"
  if [[ -z "$rc_tz" ]]; then
    warn "${label} (${rc_file}) missing 'export TZ=\"<Region/City>\"'"
  elif is_cn_mainland_tz "$rc_tz"; then
    warn "${label} (${rc_file}) exports mainland timezone TZ=${rc_tz} (align with overseas proxy exit)"
  elif [[ -n "$expected_tz" && "$expected_tz" != "unknown" && "$rc_tz" != "$expected_tz" ]]; then
    warn "${label} (${rc_file}) exports TZ=${rc_tz} (differs from system timezone ${expected_tz})"
  else
    pass "${label} (${rc_file}) exports TZ=${rc_tz}"
  fi
}

# Parse node metadata (name, server, port, type, network, grpc-service-name) from nodes.yaml
# Supports arbitrary key ordering inside each proxy entry as well as inline flow mappings.
parse_node_from_yaml() {
  local yaml_file="$1"
  local target_node="$2"
  [[ -r "$yaml_file" ]] || return 1
  python3 - "$yaml_file" "$target_node" <<'PY'
import re, sys

cfg_path, target = sys.argv[1], sys.argv[2]
lines = open(cfg_path, encoding="utf-8", errors="ignore").read().splitlines()

def clean_val(raw):
    raw = raw.strip()
    if len(raw) >= 2 and raw[0] == raw[-1] and raw[0] in ("'", '"'):
        return raw[1:-1].strip()
    return re.sub(r'\s+#.*$', '', raw).strip()

def parse_kv(cur, key, val, top_level=True):
    val = clean_val(val)
    if not val:
        return
    if top_level:
        if key == "name" and not cur["name"]: cur["name"] = val
        elif key == "server" and not cur["server"]: cur["server"] = val
        elif key == "port" and not cur["port"] and re.fullmatch(r'\d+', val): cur["port"] = val
        elif key == "type" and not cur["type"]: cur["type"] = val
        elif key == "network" and not cur["net"]: cur["net"] = val
    if key == "grpc-service-name" and not cur["grpc"]:
        cur["grpc"] = val

def parse_flow_mapping(cur, text):
    inner = text.strip()[1:-1]
    for m in re.finditer(r'([A-Za-z0-9_-]+)\s*:\s*("([^"]*)"|\'([^\']*)\'|([^,}\s]+))', inner):
        k = m.group(1)
        v = next((g for g in (m.group(3), m.group(4), m.group(5)) if g is not None), "")
        parse_kv(cur, k, v, top_level=True)

blocks = []
cur = None
item_dash_indent = None
field_indent = None

for line in lines:
    stripped = line.strip()
    if not stripped or stripped.startswith("#"):
        continue
    indent = len(line) - len(line.lstrip(" "))

    # Top-level section header outside proxies list ends current block
    if indent == 0 and re.match(r'^[a-zA-Z0-9_-]+:', line):
        if cur:
            blocks.append(cur)
            cur = None
            item_dash_indent = None
            field_indent = None
        continue

    m_item = re.match(r'^(\s*)-\s*(.*)$', line)
    if m_item and (item_dash_indent is None or indent <= item_dash_indent):
        if cur:
            blocks.append(cur)
        cur = {"name": "", "server": "", "port": "", "type": "", "net": "", "grpc": ""}
        item_dash_indent = indent
        rest = m_item.group(2).strip()
        field_indent = indent + 2
        if rest.startswith("{") and rest.endswith("}"):
            parse_flow_mapping(cur, rest)
        elif rest:
            m_kv = re.match(r'^([A-Za-z0-9_-]+)\s*:\s*(.*)$', rest)
            if m_kv:
                field_indent = line.index(m_kv.group(1), indent)
                parse_kv(cur, m_kv.group(1), m_kv.group(2), top_level=True)
        continue

    if cur is not None:
        m_kv = re.match(r'^\s*([A-Za-z0-9_-]+)\s*:\s*(.*)$', line)
        if m_kv:
            if field_indent is None or indent < field_indent:
                field_indent = indent
            is_top = (indent == field_indent)
            parse_kv(cur, m_kv.group(1), m_kv.group(2), top_level=is_top)

if cur:
    blocks.append(cur)

blocks = [b for b in blocks if b["name"] or b["server"]]
chosen = None
if target:
    for b in blocks:
        if b["name"] == target:
            chosen = b
            break
elif blocks:
    chosen = blocks[0]

if chosen:
    fields = [
        chosen["name"] or "__EMPTY__",
        chosen["server"] or "__EMPTY__",
        chosen["port"] or "__EMPTY__",
        chosen["type"] or "__EMPTY__",
        chosen["net"] or "__EMPTY__",
        chosen["grpc"] or "__EMPTY__",
    ]
    print("\t".join(fields))
else:
    print("\t".join(["__EMPTY__"] * 6))
PY
}

echo -e "${C_BOLD}wsl-mihomo-doctor — WSL2 Isolated mihomo Proxy & Anti-Leak Diagnostic (Zsh + Bash)${C_RESET}"
echo "Time: $(date -Is 2>/dev/null || date) | User: $(whoami) | LoginShell: ${SHELL_NAME} | Host: $(hostname)"
echo "Config: ${MIHOMO_CONFIG} | NodesDir: ${MIHOMO_NODES_DIR} | ShimDir: ${SHIM_DIR}"
if [[ "$(id -u)" -eq 0 ]]; then
  warn "Running as root; user shell env (BROWSER/TZ), ~/.zshrc, ~/.bashrc, ${SHIM_DIR}, and xdg-mime checks may not reflect your normal user"
fi

# ==============================================================================
# PHASE A: LOCAL CONFIGURATION & ISOLATION CHECKS
# ==============================================================================
CURRENT_PHASE="cfg"
section "1. WSL2 Network Isolation & Base Config (Static)"

if grep -qiE "microsoft|wsl" /proc/version 2>/dev/null; then
  pass "Running inside WSL environment ($(uname -r))"
else
  warn "Current kernel does not look like WSL ($(uname -r))"
fi

# Strictly parse Windows .wslconfig [wsl2] section
WIN_WSLCONFIG=""
WIN_PROFILE_LINUX=""
if has_cmd cmd.exe && has_cmd wslpath; then
  WIN_PROFILE="$(cmd.exe /c "echo %USERPROFILE%" 2>/dev/null | tr -d '\r\n')"
  if [[ -n "$WIN_PROFILE" && "$WIN_PROFILE" != "%USERPROFILE%" ]]; then
    WIN_PROFILE_LINUX="$(wslpath -u "$WIN_PROFILE" 2>/dev/null || true)"
    if [[ -n "$WIN_PROFILE_LINUX" ]]; then
      [[ -f "${WIN_PROFILE_LINUX}/.wslconfig" ]] && WIN_WSLCONFIG="${WIN_PROFILE_LINUX}/.wslconfig"
      if [[ -f "${WIN_PROFILE_LINUX}/.wslconfig.txt" ]]; then
        warn "Found stray '${WIN_PROFILE_LINUX}/.wslconfig.txt' (ensure settings are saved in '.wslconfig')"
      fi
    fi
  fi
fi

if [[ -n "$WIN_WSLCONFIG" ]] && has_cmd python3; then
  info "Parsing [wsl2] section of: ${WIN_WSLCONFIG}"
  WSL_CFG_REPORT="$(python3 - "$WIN_WSLCONFIG" <<'PY'
import configparser, sys

path = sys.argv[1]
cp = configparser.ConfigParser(strict=True, interpolation=None, comment_prefixes=('#', ';'))
try:
    with open(path, encoding="utf-8-sig", errors="replace") as f:
        cp.read_file(f)
except configparser.DuplicateOptionError as e:
    print(f"DUP_ERR {e}")
    sys.exit(0)
except Exception as e:
    print(f"PARSE_ERR {e}")
    sys.exit(0)

if not cp.has_section("wsl2"):
    print("NO_SECTION")
    sys.exit(0)

sec = cp["wsl2"]
for key in ("networkingMode", "autoProxy", "dnsTunneling", "localhostForwarding", "kernelCommandLine"):
    val = sec.get(key, "__MISSING__").strip()
    print(f"{key}={val}")
PY
)"
  if [[ "$WSL_CFG_REPORT" == DUP_ERR* ]]; then
    fail ".wslconfig has duplicate keys in [wsl2]: ${WSL_CFG_REPORT#DUP_ERR }"
  elif [[ "$WSL_CFG_REPORT" == PARSE_ERR* ]]; then
    warn "Could not parse .wslconfig cleanly: ${WSL_CFG_REPORT#PARSE_ERR }"
  elif [[ "$WSL_CFG_REPORT" == "NO_SECTION" ]]; then
    warn ".wslconfig has no [wsl2] section"
  else
    WSL_NET_MODE_CFG="$(echo "$WSL_CFG_REPORT" | awk -F= '$1=="networkingMode"{print tolower($2)}')"
    AUTO_PROXY_CFG="$(echo "$WSL_CFG_REPORT" | awk -F= '$1=="autoProxy"{print tolower($2)}')"
    DNS_TUN_CFG="$(echo "$WSL_CFG_REPORT" | awk -F= '$1=="dnsTunneling"{print tolower($2)}')"
    LOCAL_FWD_CFG="$(echo "$WSL_CFG_REPORT" | awk -F= '$1=="localhostForwarding"{print tolower($2)}')"
    KCMD_CFG="$(echo "$WSL_CFG_REPORT" | sed -n 's/^kernelCommandLine=//p')"

    if [[ "$WSL_NET_MODE_CFG" == "nat" ]]; then
      pass ".wslconfig [wsl2] networkingMode=nat"
    elif [[ "$WSL_NET_MODE_CFG" == "__missing__" ]]; then
      info ".wslconfig [wsl2] networkingMode omitted (defaults to 'nat'; verified via wslinfo below)"
    else
      warn ".wslconfig [wsl2] networkingMode='${WSL_NET_MODE_CFG}' (expected 'nat')"
    fi
    [[ "$AUTO_PROXY_CFG" == "false" ]] \
      && pass ".wslconfig [wsl2] autoProxy=false" \
      || warn ".wslconfig [wsl2] autoProxy='${AUTO_PROXY_CFG}' (expected 'false')"
    [[ "$DNS_TUN_CFG" == "false" ]] \
      && pass ".wslconfig [wsl2] dnsTunneling=false" \
      || warn ".wslconfig [wsl2] dnsTunneling='${DNS_TUN_CFG}' (expected 'false')"
    if [[ "$LOCAL_FWD_CFG" == "false" ]]; then
      pass ".wslconfig [wsl2] localhostForwarding=false (blocks host loopback exposure)"
    elif [[ "$LOCAL_FWD_CFG" == "true" || "$LOCAL_FWD_CFG" == "__missing__" ]]; then
      info ".wslconfig [wsl2] localhostForwarding enabled/default (ensure mihomo API secret is configured)"
    else
      warn ".wslconfig [wsl2] localhostForwarding='${LOCAL_FWD_CFG}'"
    fi
    if echo "$KCMD_CFG" | grep -q 'ipv6\.disable=1'; then
      pass ".wslconfig [wsl2] kernelCommandLine includes ipv6.disable=1"
    else
      warn ".wslconfig [wsl2] kernelCommandLine missing ipv6.disable=1"
    fi
  fi
else
  info "Could not auto-read Windows .wslconfig (verify %USERPROFILE%\\.wslconfig on Win11)"
fi

# Authoritative runtime networking mode via wslinfo
WSL_NET_MODE_RUNTIME=""
if has_cmd wslinfo; then
  WSL_NET_MODE_RUNTIME="$(wslinfo --networking-mode 2>/dev/null | tr -d '\r\n' | tr '[:upper:]' '[:lower:]' || true)"
  if [[ "$WSL_NET_MODE_RUNTIME" == "nat" ]]; then
    pass "Runtime networking mode (wslinfo --networking-mode): nat"
  elif [[ -n "$WSL_NET_MODE_RUNTIME" ]]; then
    fail "Runtime networking mode (wslinfo --networking-mode): '${WSL_NET_MODE_RUNTIME}' (expected 'nat')"
  else
    warn "wslinfo --networking-mode returned empty output"
  fi
else
  info "wslinfo not found; verifying via eth0 IPv4 configuration"
fi

# Runtime eth0 IPv4 check
ETH0_IP="$(ip -4 -o addr show dev eth0 2>/dev/null | awk '{print $4}' | head -n1)"
ETH0_GW="$(ip -4 route show default dev eth0 2>/dev/null | awk '{print $3}' | head -n1)"
if [[ -n "$ETH0_IP" ]]; then
  if [[ "$WSL_NET_MODE_RUNTIME" == "nat" ]]; then
    pass "Runtime eth0 IPv4=${ETH0_IP}${ETH0_GW:+, gw=${ETH0_GW}}"
  elif [[ -n "$ETH0_GW" ]]; then
    info "Runtime eth0 IPv4=${ETH0_IP}, gw=${ETH0_GW}"
  else
    warn "eth0 has IPv4=${ETH0_IP} with no default route on eth0"
  fi
else
  fail "No IPv4 address on eth0"
fi

# Kernel & route IPv6 isolation check
if grep -qw 'ipv6\.disable=1' /proc/cmdline 2>/dev/null; then
  pass "Kernel /proc/cmdline confirms ipv6.disable=1 is active"
else
  warn "Kernel /proc/cmdline missing ipv6.disable=1 (set in .wslconfig and run 'wsl --shutdown')"
fi

IPV6_KERNEL_OFF=0
if [[ ! -f /proc/net/if_inet6 ]] || [[ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 0)" == "1" ]]; then
  IPV6_KERNEL_OFF=1
fi
IPV6_GLOBAL_ADDRS="$(ip -6 addr show scope global 2>/dev/null || true)"
IPV6_DEF_ROUTE="$(ip -6 route show default 2>/dev/null || true)"

if [[ "$IPV6_KERNEL_OFF" -eq 1 && -z "$IPV6_GLOBAL_ADDRS" && -z "$IPV6_DEF_ROUTE" ]]; then
  pass "IPv6 disabled in kernel with zero global IPv6 addresses or routes"
elif [[ -z "$IPV6_GLOBAL_ADDRS" && -z "$IPV6_DEF_ROUTE" ]]; then
  warn "IPv6 stack loaded in kernel (no global IPv6 address/route active; recommend ipv6.disable=1)"
else
  fail "Active global IPv6 address or default route detected (IPv6 leak risk)"
fi

# Verify shell has no global proxy env vars injected
LEAKED_PROXY=""
for v in http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY; do
  if [[ -n "${!v:-}" ]]; then
    LEAKED_PROXY+="${v}=${!v} "
  fi
done
if [[ -z "$LEAKED_PROXY" ]]; then
  pass "No global proxy env vars in shell (autoProxy isolation clean)"
else
  warn "Global proxy env vars present in current shell: ${LEAKED_PROXY}"
fi

# Strictly parse /etc/wsl.conf
GEN_HOSTS_CFG=""
if [[ -f /etc/wsl.conf ]] && has_cmd python3; then
  WSLCONF_OUT="$(python3 - /etc/wsl.conf <<'PY'
import configparser, sys
cp = configparser.ConfigParser(strict=True, interpolation=None, comment_prefixes=('#', ';'))
try:
    with open(sys.argv[1], encoding="utf-8", errors="replace") as f:
        cp.read_file(f)
except Exception as e:
    print(f"ERR {e}")
    sys.exit(0)
systemd = cp.get("boot", "systemd", fallback="MISSING").strip().lower()
gen_resolv = cp.get("network", "generateResolvConf", fallback="MISSING").strip().lower()
gen_hosts = cp.get("network", "generateHosts", fallback="MISSING").strip().lower()
use_win_tz = cp.get("time", "useWindowsTimezone", fallback="MISSING").strip().lower()
print(f"systemd={systemd}")
print(f"generateResolvConf={gen_resolv}")
print(f"generateHosts={gen_hosts}")
print(f"useWindowsTimezone={use_win_tz}")
PY
)"
  if [[ "$WSLCONF_OUT" == ERR* ]]; then
    fail "Error parsing /etc/wsl.conf: ${WSLCONF_OUT#ERR }"
  else
    echo "$WSLCONF_OUT" | grep -q '^systemd=true$' \
      && pass "/etc/wsl.conf [boot] systemd=true" \
      || fail "/etc/wsl.conf missing [boot] systemd=true"
    echo "$WSLCONF_OUT" | grep -q '^generateResolvConf=false$' \
      && pass "/etc/wsl.conf [network] generateResolvConf=false" \
      || warn "/etc/wsl.conf missing [network] generateResolvConf=false"
    echo "$WSLCONF_OUT" | grep -q '^useWindowsTimezone=false$' \
      && pass "/etc/wsl.conf [time] useWindowsTimezone=false" \
      || warn "/etc/wsl.conf missing [time] useWindowsTimezone=false (prevents host timezone overwrite)"
    GEN_HOSTS_CFG="$(echo "$WSLCONF_OUT" | awk -F= '$1=="generateHosts"{print $2}')"
  fi
else
  fail "/etc/wsl.conf missing (or python3 unavailable)"
fi

# Verify /etc/hosts integrity
CUR_HOST="$(hostname 2>/dev/null || true)"
if [[ -f /etc/hosts ]]; then
  if grep -qE '^\s*127\.0\.0\.1\s+.*\blocalhost\b' /etc/hosts; then
    pass "/etc/hosts maps 127.0.0.1 -> localhost"
  else
    fail "/etc/hosts missing '127.0.0.1 localhost' (OAuth callbacks and local tools require it)"
  fi
  if [[ "$GEN_HOSTS_CFG" == "false" && -n "$CUR_HOST" ]]; then
    if grep -qE "^\s*127\.(0\.0\.1|0\.1\.1)\s+.*\b${CUR_HOST}\b" /etc/hosts; then
      pass "/etc/hosts maps current hostname '${CUR_HOST}'"
    else
      warn "/etc/wsl.conf sets generateHosts=false, but /etc/hosts lacks an entry for '${CUR_HOST}'"
    fi
  fi
fi

# PID 1, systemd-resolved, systemd-timesyncd, and /etc/resolv.conf
PID1_COMM="$(ps -p 1 -o comm= 2>/dev/null | tr -d '[:space:]' || true)"
if [[ "$PID1_COMM" == "systemd" ]]; then
  pass "PID 1 is systemd"
else
  warn "PID 1 is '${PID1_COMM:-unknown}' (expected systemd)"
fi

if has_cmd systemctl && systemctl is-active --quiet systemd-resolved 2>/dev/null; then
  warn "systemd-resolved is active (disable so mihomo TUN cleanly hijacks UDP/TCP 53)"
else
  pass "systemd-resolved is inactive"
fi

if has_cmd systemctl && systemctl is-active --quiet systemd-timesyncd 2>/dev/null; then
  warn "systemd-timesyncd is active (disable in WSL to avoid conflict with Hyper-V clock sync)"
else
  pass "systemd-timesyncd is inactive (Hyper-V host UTC sync active)"
fi

if [[ -f /etc/resolv.conf ]]; then
  NS_LINES="$(grep -E '^\s*nameserver\s+' /etc/resolv.conf | awk '{print $2}' | tr '\n' ' ')"
  if [[ -z "$NS_LINES" ]]; then
    fail "/etc/resolv.conf has no nameserver entry"
  elif echo "$NS_LINES" | grep -q '10\.255\.255\.254'; then
    warn "/etc/resolv.conf points to 10.255.255.254 (${NS_LINES}); check dnsTunneling=false"
  elif echo "$NS_LINES" | grep -q '127\.0\.0\.53'; then
    warn "/etc/resolv.conf points to 127.0.0.53 (${NS_LINES}); set 'nameserver 1.1.1.1'"
  else
    pass "/etc/resolv.conf nameserver(s): ${NS_LINES}"
  fi
else
  fail "/etc/resolv.conf is missing"
fi

# ==============================================================================
section "2. mihomo Core, Modular nodes.d, Config Security & TUN Routing"

if [[ -x "$MIHOMO_BIN" ]]; then
  MIHOMO_VER="$("$MIHOMO_BIN" -v 2>/dev/null | head -n1)"
  pass "mihomo binary found: ${MIHOMO_VER:-$MIHOMO_BIN}"
else
  fail "mihomo binary not found or not executable at ${MIHOMO_BIN}"
fi

if has_cmd systemctl; then
  if systemctl is-active --quiet mihomo 2>/dev/null; then
    pass "systemd service 'mihomo' is active (running)"
  else
    fail "systemd service 'mihomo' is NOT running (run: sudo systemctl status mihomo)"
  fi
fi

# Modular nodes.d/*.yaml -> mihomo-build-nodes -> nodes.yaml contract
if [[ -d "$MIHOMO_NODES_DIR" ]]; then
  NODE_YAML_CNT="$(find "$MIHOMO_NODES_DIR" -maxdepth 1 -type f -name '*.yaml' 2>/dev/null | wc -l | tr -d ' ')"
  if [[ "${NODE_YAML_CNT:-0}" -gt 0 ]]; then
    pass "Modular node directory ${MIHOMO_NODES_DIR} contains ${NODE_YAML_CNT} *.yaml file(s)"
  else
    fail "Modular node directory ${MIHOMO_NODES_DIR} contains 0 *.yaml files"
  fi
else
  fail "Modular node directory ${MIHOMO_NODES_DIR} does not exist"
fi

if [[ -x "$MIHOMO_BUILD_BIN" ]]; then
  pass "Node aggregator ${MIHOMO_BUILD_BIN} is installed and executable"
else
  fail "Node aggregator ${MIHOMO_BUILD_BIN} is missing or not executable"
fi

if [[ -f "$MIHOMO_NODES_FILE" ]]; then
  if [[ -r "$MIHOMO_NODES_FILE" ]]; then
    pass "Aggregated node provider file is present and readable: ${MIHOMO_NODES_FILE}"
  else
    warn "Aggregated node provider file ${MIHOMO_NODES_FILE} exists but is not readable by $(whoami) (ensure /etc/mihomo has group $(id -gn) and mode 2750)"
  fi
else
  fail "Aggregated node provider file ${MIHOMO_NODES_FILE} missing (run: sudo ${MIHOMO_BUILD_BIN})"
fi

if [[ -f "$MIHOMO_SERVICE" ]]; then
  if grep -qE '^\s*ExecStartPre=.*mihomo-build-nodes' "$MIHOMO_SERVICE"; then
    pass "mihomo.service runs ExecStartPre=${MIHOMO_BUILD_BIN}"
  else
    fail "mihomo.service missing ExecStartPre=${MIHOMO_BUILD_BIN}"
  fi
  if grep -qE '^\s*ExecStartPre=.*mihomo\s+-t' "$MIHOMO_SERVICE"; then
    pass "mihomo.service runs ExecStartPre config syntax check (mihomo -t)"
  else
    warn "mihomo.service missing ExecStartPre=/usr/local/bin/mihomo -t -d /etc/mihomo"
  fi
else
  fail "systemd unit file missing at ${MIHOMO_SERVICE}"
fi

# Inspect config.yaml
if [[ -f "$MIHOMO_CONFIG" ]]; then
  if [[ ! -r "$MIHOMO_CONFIG" ]]; then
    warn "${MIHOMO_CONFIG} is not readable by $(whoami) (set 640 root:$(id -gn) or pass --secret)"
  else
    if [[ -x "$MIHOMO_BIN" ]]; then
      if "$MIHOMO_BIN" -t -d "$MIHOMO_DIR" -f "$MIHOMO_CONFIG" >/dev/null 2>&1; then
        pass "mihomo config syntax check passed (mihomo -t)"
      else
        fail "mihomo config syntax check FAILED (run: sudo ${MIHOMO_BIN} -t -d ${MIHOMO_DIR} -f ${MIHOMO_CONFIG})"
      fi
    fi

    if grep -qE '^\s*global-client-fingerprint:' "$MIHOMO_CONFIG"; then
      fail "config.yaml sets global-client-fingerprint (configure per-node client-fingerprint in nodes.d/*.yaml instead)"
    else
      pass "config.yaml delegates client-fingerprint per node"
    fi

    if grep -qE '^\s*path:\s*["'\'']?\./nodes\.yaml["'\'']?' "$MIHOMO_CONFIG" || grep -qE "^\s*path:\s*[\"']?${MIHOMO_NODES_FILE}[\"']?" "$MIHOMO_CONFIG"; then
      pass "config.yaml proxy-providers references nodes.yaml"
    else
      warn "config.yaml proxy-providers does not reference ./nodes.yaml"
    fi

    if grep -qE "^\s*-\s*name:\s*[\"']?${PROXY_GROUP_NAME}[\"']?\s*(#.*)?$" "$MIHOMO_CONFIG"; then
      pass "config.yaml defines proxy-group '${PROXY_GROUP_NAME}'"
    else
      warn "config.yaml missing proxy-group '${PROXY_GROUP_NAME}'"
    fi

    if grep -qE "^\s*-\s*name:\s*[\"']?${HTTP_INBOUND_NAME}[\"']?\s*(#.*)?$" "$MIHOMO_CONFIG" && grep -qE "^\s*-\s*IN-NAME,${HTTP_INBOUND_NAME},${PROXY_GROUP_NAME}\b" "$MIHOMO_CONFIG"; then
      pass "config.yaml routes inbound '${HTTP_INBOUND_NAME}' -> '${PROXY_GROUP_NAME}'"
    else
      warn "config.yaml missing listener '${HTTP_INBOUND_NAME}' or rule 'IN-NAME,${HTTP_INBOUND_NAME},${PROXY_GROUP_NAME}'"
    fi

    DNS_LISTEN="$(python3 - "$MIHOMO_CONFIG" <<'PY'
import re, sys
in_dns = False
for line in open(sys.argv[1], encoding="utf-8", errors="ignore"):
    if re.match(r'^dns:\s*(#.*)?$', line):
        in_dns = True; continue
    if in_dns:
        if re.match(r'^[a-zA-Z0-9_-]+:', line):
            break
        m = re.match(r'^\s+listen:\s*["\']?([^"\'#\s]+)', line)
        if m:
            print(m.group(1)); break
PY
)"
    if [[ "$DNS_LISTEN" == 127.0.0.1:* ]]; then
      pass "mihomo DNS listen restricted to loopback: ${DNS_LISTEN}"
    elif [[ "$DNS_LISTEN" == 0.0.0.0:* ]]; then
      warn "mihomo DNS listen is '${DNS_LISTEN}' (restrict to 127.0.0.1:1053)"
    else
      info "mihomo DNS listen: ${DNS_LISTEN:-not found}"
    fi

    CFG_SECRET="$(python3 - "$MIHOMO_CONFIG" <<'PY'
import re, sys
for line in open(sys.argv[1], encoding="utf-8", errors="ignore"):
    m = re.match(r'^secret:\s*(?:"([^"]*)"|\'([^\']*)\'|([^#\s]*))', line)
    if m:
        print(next((g for g in m.groups() if g is not None), "")); break
PY
)"
    if [[ -n "$CFG_SECRET" && "$CFG_SECRET" != "YOUR_API_SECRET" ]]; then
      pass "mihomo controller API secret is configured"
      [[ -z "$API_SECRET" ]] && API_SECRET="$CFG_SECRET"
    elif [[ "$CFG_SECRET" == "YOUR_API_SECRET" ]]; then
      warn "mihomo controller API secret is placeholder 'YOUR_API_SECRET' (generate with: openssl rand -hex 24)"
      [[ -z "$API_SECRET" ]] && API_SECRET="$CFG_SECRET"
    else
      warn "mihomo controller API has no secret set (generate with: openssl rand -hex 24)"
    fi

    CFG_MTU="$(python3 - "$MIHOMO_CONFIG" <<'PY'
import re, sys
in_tun = False
for line in open(sys.argv[1], encoding="utf-8", errors="ignore"):
    if re.match(r'^tun:\s*(#.*)?$', line):
        in_tun = True; continue
    if in_tun:
        if re.match(r'^[a-zA-Z0-9_-]+:', line):
            break
        m = re.match(r'^\s+mtu:\s*(\d+)', line)
        if m:
            print(m.group(1)); break
PY
)"
    if [[ -n "$CFG_MTU" && "$CFG_MTU" -le 1500 ]]; then
      pass "mihomo TUN mtu explicitly set to ${CFG_MTU}"
    else
      warn "mihomo TUN mtu is '${CFG_MTU:-unset}' (set mtu: 1400 for WSL2 stability)"
    fi

    grep -qE '^\s*ipv6:\s*false\b' "$MIHOMO_CONFIG" \
      && pass "mihomo ipv6: false configured" \
      || warn "mihomo ipv6: false not found in config.yaml"
    grep -qE '^\s*-\s*AND,\(\(NETWORK,UDP\),\(DST-PORT,443\)\),REJECT' "$MIHOMO_CONFIG" \
      && pass "QUIC (UDP 443) REJECT rule present (enforces TCP/TLS)" \
      || info "QUIC (UDP 443) REJECT rule not present"
    grep -qE '^\s*-\s*(PROCESS-NAME,chrome,|PROCESS-PATH-REGEX,.*/chrome)' "$MIHOMO_CONFIG" \
      && pass "Linux Chrome process-locking rule present in config.yaml" \
      || fail "Linux Chrome process-locking rule missing in config.yaml"
    grep -qE '^\s*-\s*MATCH,DIRECT\b' "$MIHOMO_CONFIG" \
      && pass "Default rule MATCH,DIRECT present (non-proxied traffic stays direct)" \
      || warn "Default rule MATCH,DIRECT not found in config.yaml"
  fi
else
  fail "mihomo config not found at ${MIHOMO_CONFIG}"
fi

# TUN interface & kernel routing table check
TUN_LINK_LINE="$(ip link show dev "$TUN_DEVICE" 2>/dev/null | head -n1 || true)"
if [[ -n "$TUN_LINK_LINE" ]]; then
  if echo "$TUN_LINK_LINE" | grep -qE '<[^>]*\bUP\b[^>]*>'; then
    TUN_MTU="$(echo "$TUN_LINK_LINE" | awk '{for(i=1;i<=NF;i++) if($i=="mtu") print $(i+1)}')"
    TUN_ADDR="$(ip -4 -o addr show dev "$TUN_DEVICE" 2>/dev/null | awk '{print $4}' | tr '\n' ' ')"
    if [[ -n "$TUN_ADDR" ]]; then
      if [[ -n "$TUN_MTU" && "$TUN_MTU" -le 1500 ]]; then
        pass "TUN '${TUN_DEVICE}' UP, IPv4=${TUN_ADDR}MTU=${TUN_MTU}"
      else
        warn "TUN '${TUN_DEVICE}' UP, IPv4=${TUN_ADDR}MTU=${TUN_MTU:-unknown} (>1500)"
      fi
    else
      fail "TUN '${TUN_DEVICE}' is UP but has no IPv4 address"
    fi
  else
    fail "TUN '${TUN_DEVICE}' exists but is DOWN (${TUN_LINK_LINE})"
  fi

  if ip route show table all 2>/dev/null | grep -q "dev ${TUN_DEVICE}\b"; then
    pass "Kernel routing table has active routes via '${TUN_DEVICE}'"
  else
    fail "No kernel routes referencing '${TUN_DEVICE}' in 'ip route show table all'"
  fi
else
  fail "TUN interface '${TUN_DEVICE}' does not exist"
fi

# Listening ports check
if has_cmd ss; then
  if ss -tln 2>/dev/null | grep -qE "${MIHOMO_PROXY_HOST}:${MIHOMO_PROXY_PORT}\b|0\.0\.0\.0:${MIHOMO_PROXY_PORT}\b"; then
    pass "Local HTTP proxy port ${MIHOMO_PROXY_HOST}:${MIHOMO_PROXY_PORT} is listening"
  else
    fail "Local HTTP proxy port ${MIHOMO_PROXY_HOST}:${MIHOMO_PROXY_PORT} is NOT listening"
  fi
  if ss -tln 2>/dev/null | grep -qE "${CTRL_HOST}:${CTRL_PORT}\b"; then
    pass "mihomo controller port ${CTRL_HOST}:${CTRL_PORT} is listening"
  else
    warn "mihomo controller port ${CTRL_HOST}:${CTRL_PORT} is not listening"
  fi
fi

# Optional per-node traffic collector check (mihomo-trafficd / mihomo-traffic)
TRAFFIC_SERVICE="/etc/systemd/system/mihomo-trafficd.service"
TRAFFIC_CLI="/usr/local/bin/mihomo-traffic"
TRAFFIC_STATE="${MIHOMO_TRAFFIC_FILE:-/var/lib/mihomo-traffic/stats.json}"
if [[ -f "$TRAFFIC_SERVICE" ]]; then
  if has_cmd systemctl && systemctl is-active --quiet mihomo-trafficd 2>/dev/null; then
    pass "Optional traffic collector 'mihomo-trafficd' is active (running)"
  else
    warn "Optional traffic collector unit exists at ${TRAFFIC_SERVICE}, but 'mihomo-trafficd' is NOT active"
  fi
  if [[ -x "$TRAFFIC_CLI" ]]; then
    pass "Optional traffic query CLI installed: ${TRAFFIC_CLI}"
  else
    warn "Optional traffic query CLI missing or not executable at ${TRAFFIC_CLI}"
  fi
  if [[ -r "$TRAFFIC_STATE" ]]; then
    if has_cmd python3 && python3 -c 'import json, sys; json.load(open(sys.argv[1], encoding="utf-8"))' "$TRAFFIC_STATE" >/dev/null 2>&1; then
      pass "Traffic stats file readable and valid JSON: ${TRAFFIC_STATE}"
    else
      warn "Traffic stats file exists at ${TRAFFIC_STATE}, but failed JSON validation"
    fi
  else
    warn "Traffic stats file missing or unreadable: ${TRAFFIC_STATE}"
  fi
else
  info "Optional traffic collector (mihomo-trafficd) not installed (skipping)"
fi

# ==============================================================================
section "3. System Environment, Dual-Shell, Chrome, Git & CLI Shims"

SYS_TZ="$(timedatectl show -p Timezone --value 2>/dev/null || cat /etc/timezone 2>/dev/null || echo unknown)"
if [[ -z "$SYS_TZ" || "$SYS_TZ" == "unknown" ]]; then
  fail "System timezone could not be determined"
elif is_cn_mainland_tz "$SYS_TZ"; then
  fail "System timezone is '${SYS_TZ}' (matches mainland host; align with overseas proxy exit timezone)"
elif [[ "$SYS_TZ" == */* ]]; then
  pass "System timezone is overseas IANA zone: ${SYS_TZ} (live exit alignment checked in Section 4)"
else
  warn "System timezone is '${SYS_TZ}' (expected IANA Region/City timezone matching proxy exit)"
fi

CUR_LANG="${LANG:-$(locale 2>/dev/null | grep '^LANG=' | cut -d= -f2)}"
if [[ "$CUR_LANG" == "en_US.UTF-8" || "$CUR_LANG" == "en_US.utf8" ]]; then
  pass "System locale LANG is ${CUR_LANG}"
else
  warn "System locale LANG is '${CUR_LANG:-unset}' (expected en_US.UTF-8)"
fi

if [[ -f /etc/default/locale ]] && grep -qE '^\s*LC_ALL=' /etc/default/locale; then
  warn "/etc/default/locale sets global LC_ALL (set LANG=en_US.UTF-8 only)"
else
  pass "/etc/default/locale does not force global LC_ALL"
fi

# Dual-shell RC check (Zsh + Bash)
check_shell_rc "$HOME/.zshrc" "Zsh" "$SYS_TZ"
if [[ -f "$HOME/.zshrc" ]]; then
  if grep -qE '^[[:space:]]*typeset[[:space:]]+-U[[:space:]]+path' "$HOME/.zshrc"; then
    pass "Zsh (~/.zshrc) enables 'typeset -U path' (deduplicates PATH)"
  else
    info "Zsh (~/.zshrc) does not enable 'typeset -U path'"
  fi
fi
check_shell_rc "$HOME/.bashrc" "Bash" "$SYS_TZ"

if [[ -f /etc/environment ]]; then
  if grep -qE '^[[:space:]]*BROWSER=.*google-chrome' /etc/environment; then
    pass "/etc/environment sets BROWSER for non-shell launchers"
  else
    info "/etc/environment does not set BROWSER"
  fi
fi

# Linux Chrome binary & silent background launcher
CHROME_BIN="$(command -v google-chrome || command -v google-chrome-stable || true)"
if [[ -n "$CHROME_BIN" ]]; then
  CHROME_REAL="$(readlink -f "$CHROME_BIN" 2>/dev/null || echo "$CHROME_BIN")"
  pass "Linux Chrome installed: ${CHROME_BIN} -> ${CHROME_REAL}"
else
  fail "Linux Chrome not found in PATH"
fi

if [[ -x "$CHROME_LAUNCHER_BIN" ]]; then
  pass "Silent background Chrome launcher installed: ${CHROME_LAUNCHER_BIN}"
else
  warn "Silent background Chrome launcher missing at ${CHROME_LAUNCHER_BIN}"
fi

# Beijing-time Git wrapper check
if [[ -x "$GIT_WRAPPER_BIN" ]] && grep -q 'Asia/Shanghai' "$GIT_WRAPPER_BIN" 2>/dev/null; then
  RESOLVED_GIT="$(command -v git 2>/dev/null || true)"
  if [[ "$RESOLVED_GIT" == "$GIT_WRAPPER_BIN" ]]; then
    pass "Beijing-time git wrapper active: ${GIT_WRAPPER_BIN}"
  else
    warn "Beijing-time git wrapper exists at ${GIT_WRAPPER_BIN}, but PATH resolves 'git' to '${RESOLVED_GIT:-none}'"
  fi
else
  warn "Beijing-time git wrapper missing at ${GIT_WRAPPER_BIN}"
fi

# 3-layer default browser lock
if [[ "${BROWSER:-}" == *"google-chrome"* ]]; then
  pass "Current shell BROWSER env var locked to Linux Chrome: ${BROWSER}"
else
  fail "Current shell BROWSER env var is '${BROWSER:-unset}' (expected /usr/bin/google-chrome)"
fi

if has_cmd xdg-mime; then
  XDG_HTTPS="$(xdg-mime query default x-scheme-handler/https 2>/dev/null || true)"
  XDG_HTML="$(xdg-mime query default text/html 2>/dev/null || true)"
  if [[ "$XDG_HTTPS" == "google-chrome.desktop" && "$XDG_HTML" == "google-chrome.desktop" ]]; then
    pass "xdg-mime https & text/html handlers locked to google-chrome.desktop"
  else
    warn "xdg-mime handlers: https='${XDG_HTTPS:-unset}', text/html='${XDG_HTML:-unset}' (expected google-chrome.desktop)"
  fi
fi

if has_cmd update-alternatives; then
  ALT_WWW="$(update-alternatives --query x-www-browser 2>/dev/null | awk '/^Value:/{print $2}')"
  if [[ "$ALT_WWW" == *"google-chrome"* ]]; then
    pass "x-www-browser alternative locked to ${ALT_WWW}"
  else
    warn "x-www-browser alternative is '${ALT_WWW:-unset}'"
  fi
fi

# CJK fonts check
if has_cmd fc-list && fc-list :lang=zh 2>/dev/null | grep -q .; then
  pass "CJK fonts installed"
else
  warn "No CJK fonts detected (install fonts-noto-cjk)"
fi

# Chrome managed anti-leak policies
if [[ -d "$CHROME_POLICY_DIR" ]] && ls "${CHROME_POLICY_DIR}"/*.json >/dev/null 2>&1; then
  if has_cmd python3; then
    POLICY_OUT="$(python3 - "$CHROME_POLICY_DIR" <<'PY'
import glob, json, os, sys
merged = {}
errors = []
for p in sorted(glob.glob(os.path.join(sys.argv[1], "*.json"))):
    try:
        with open(p, encoding="utf-8") as f:
            data = json.load(f)
            if isinstance(data, dict):
                merged.update(data)
    except Exception as e:
        errors.append(f"{p}: {e}")
if errors:
    print("JSON_ERR " + "; ".join(errors))
    sys.exit(0)
for k in ("WebRtcIPHandling", "DnsOverHttpsMode", "DefaultGeolocationSetting", "NetworkPredictionOptions"):
    print(f"{k}={merged.get(k, 'MISSING')}")
PY
)"
    if [[ "$POLICY_OUT" == JSON_ERR* ]]; then
      fail "Invalid JSON in ${CHROME_POLICY_DIR}: ${POLICY_OUT#JSON_ERR }"
    else
      echo "$POLICY_OUT" | grep -q '^WebRtcIPHandling=disable_non_proxied_udp$' \
        && pass "Chrome policy (disk) WebRtcIPHandling=disable_non_proxied_udp" \
        || fail "Chrome policy (disk) WebRtcIPHandling is not 'disable_non_proxied_udp'"
      echo "$POLICY_OUT" | grep -q '^DnsOverHttpsMode=off$' \
        && pass "Chrome policy (disk) DnsOverHttpsMode=off" \
        || fail "Chrome policy (disk) DnsOverHttpsMode is not 'off'"
      echo "$POLICY_OUT" | grep -q '^DefaultGeolocationSetting=2$' \
        && pass "Chrome policy (disk) DefaultGeolocationSetting=2" \
        || warn "Chrome policy (disk) DefaultGeolocationSetting is not 2"
      echo "$POLICY_OUT" | grep -q '^NetworkPredictionOptions=2$' \
        && pass "Chrome policy (disk) NetworkPredictionOptions=2" \
        || warn "Chrome policy (disk) NetworkPredictionOptions is not 2"
    fi
  fi
else
  fail "No Chrome managed policy JSON found in ${CHROME_POLICY_DIR}"
fi

# CLI shim runner check (/usr/local/bin/mihomo-run + ~/.local/mihomo-shims/<cli>)
SHIM_BASE="$(basename "$SHIM_DIR")"
RUNNER_BASE="$(basename "$MIHOMO_RUNNER_BIN")"
if [[ -x "$MIHOMO_RUNNER_BIN" ]]; then
  if grep -qE '^\s*(export\s+)?(ALL_PROXY|all_proxy)=' "$MIHOMO_RUNNER_BIN"; then
    warn "${MIHOMO_RUNNER_BIN} sets ALL_PROXY/all_proxy (use HTTP_PROXY/HTTPS_PROXY only)"
  else
    pass "Global proxy runner ${MIHOMO_RUNNER_BIN} present (HTTP/HTTPS proxy only)"
  fi
  if grep -qE "${MIHOMO_PROXY_PORT}" "$MIHOMO_RUNNER_BIN" && grep -qE 'nc\s|timeout|/dev/tcp|socket' "$MIHOMO_RUNNER_BIN"; then
    pass "${MIHOMO_RUNNER_BIN} includes fail-closed port pre-check for :${MIHOMO_PROXY_PORT}"
  else
    warn "${MIHOMO_RUNNER_BIN} missing fail-closed port pre-check for :${MIHOMO_PROXY_PORT}"
  fi
  if grep -q "$SHIM_BASE" "$MIHOMO_RUNNER_BIN"; then
    pass "${MIHOMO_RUNNER_BIN} strips '${SHIM_BASE}' from PATH to prevent recursion"
  else
    fail "${MIHOMO_RUNNER_BIN} does not strip '${SHIM_BASE}' from PATH (recursion risk)"
  fi
else
  fail "Global proxy runner ${MIHOMO_RUNNER_BIN} not found or not executable"
fi

# Ensure ~/.local/bin remains free of proxy shims
ACCIDENTAL_SHIMS=""
if [[ -d "$HOME/.local/bin" ]]; then
  for f in "$HOME/.local/bin"/*; do
    [[ -f "$f" ]] || continue
    if grep -q "$RUNNER_BASE" "$f" 2>/dev/null; then
      ACCIDENTAL_SHIMS+="$(basename "$f") "
    fi
  done
fi
if [[ -n "$ACCIDENTAL_SHIMS" ]]; then
  fail "Proxy shim(s) placed in ~/.local/bin/ (${ACCIDENTAL_SHIMS}); isolate them in ${SHIM_DIR}"
else
  pass "No proxy shims colliding inside ~/.local/bin/ (isolated in ${SHIM_DIR})"
fi

# Build combined deduplicated list: core CLIs + any additional shims installed in SHIM_DIR
CLEAN_PATH_NO_SHIM="$(strip_dir_from_path "$PATH" "$SHIM_DIR")"
ALL_SHIM_CLIS="$(
  {
    for c in $CORE_SHIM_CLIS; do echo "$c"; done
    if [[ -d "$SHIM_DIR" ]]; then
      for f in "$SHIM_DIR"/*; do
        [[ -f "$f" ]] && basename "$f"
      done
    fi
  } | awk '!seen[$0]++'
)"

for cli in $ALL_SHIM_CLIS; do
  SHIM_PATH="${SHIM_DIR}/${cli}"
  RESOLVED_CMD="$(command -v "$cli" 2>/dev/null || true)"
  REAL_CMD="$(PATH="$CLEAN_PATH_NO_SHIM" command -v "$cli" 2>/dev/null || true)"

  if [[ -x "$SHIM_PATH" ]] && grep -q "$RUNNER_BASE" "$SHIM_PATH"; then
    if [[ "$RESOLVED_CMD" == "$SHIM_PATH" ]]; then
      if [[ -n "$REAL_CMD" ]]; then
        pass "CLI '${cli}': shim ${SHIM_PATH} -> real binary ${REAL_CMD}"
      else
        fail "CLI '${cli}': shim exists at ${SHIM_PATH}, but real binary not found in remaining PATH"
      fi
    else
      warn "CLI '${cli}': shim exists at ${SHIM_PATH}, but PATH resolves '${cli}' to '${RESOLVED_CMD:-none}'"
    fi
  else
    warn "Proxy shim missing for CLI '${cli}' at ${SHIM_PATH}"
  fi
done

# Ubuntu automatic security update timer
if has_cmd systemctl; then
  if systemctl is-active --quiet apt-daily.timer 2>/dev/null; then
    pass "apt-daily.timer is active (routes via MATCH,DIRECT)"
  else
    info "apt-daily.timer is inactive"
  fi
fi

# ==============================================================================
# PHASE B: LIVE NETWORK, ACTIVE NODE, DNS & SPLIT-ROUTING PROBES
# ==============================================================================
CURRENT_PHASE="net"
section "4. Live Connectivity, Active Proxy Node, Clock Drift & Split Routing"

EXIT_TZ=""
EXIT_IP=""
DIRECT_IP=""
ACTIVE_NODE="$PROXY_NODE_NAME"

# Auto-detect active node selected in PROXY_GROUP_NAME via controller API
if [[ "$SKIP_NETWORK" -eq 0 && -z "$ACTIVE_NODE" ]] && has_cmd curl && has_cmd python3; then
  ENC_GROUP="$(python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$PROXY_GROUP_NAME" 2>/dev/null || echo "$PROXY_GROUP_NAME")"
  GROUP_JSON="$(mihomo_api "/proxies/${ENC_GROUP}" 5)"
  if [[ -n "$GROUP_JSON" ]]; then
    DETECTED_NOW="$(python3 - "$GROUP_JSON" <<'PY'
import json, sys
try:
    d = json.loads(sys.argv[1])
    print(d.get("now") or "")
except Exception:
    print("")
PY
)"
    if [[ -n "$DETECTED_NOW" ]]; then
      ACTIVE_NODE="$DETECTED_NOW"
      pass "Active node selected in group '${PROXY_GROUP_NAME}': ${ACTIVE_NODE}"
    fi
  fi
fi

# Parse active node metadata from /etc/mihomo/nodes.yaml
NODE_SERVER=""
NODE_PORT=""
NODE_TYPE=""
NODE_NET=""
NODE_GRPC_SVC=""

if has_cmd python3 && [[ -r "$MIHOMO_NODES_FILE" ]]; then
  IFS=$'\t' read -r P_NAME P_SRV P_PORT P_TYPE P_NET P_GRPC < <(parse_node_from_yaml "$MIHOMO_NODES_FILE" "$ACTIVE_NODE")
  if [[ "${P_SRV:-}" != "__EMPTY__" && -n "${P_SRV:-}" ]]; then
    [[ -z "$ACTIVE_NODE" && "${P_NAME:-}" != "__EMPTY__" ]] && ACTIVE_NODE="$P_NAME"
    NODE_SERVER="$P_SRV"
    [[ "${P_PORT:-}" != "__EMPTY__" ]] && NODE_PORT="$P_PORT"
    [[ "${P_TYPE:-}" != "__EMPTY__" ]] && NODE_TYPE="$P_TYPE"
    [[ "${P_NET:-}" != "__EMPTY__" ]] && NODE_NET="$P_NET"
    [[ "${P_GRPC:-}" != "__EMPTY__" ]] && NODE_GRPC_SVC="$P_GRPC"
  fi
fi

if [[ -n "$NODE_SERVER" && -n "$NODE_PORT" ]]; then
  if [[ "$NODE_SERVER" == YOUR_* ]]; then
    fail "Proxy node server in ${MIHOMO_NODES_FILE} is still a placeholder (${NODE_SERVER})"
  else
    pass "Parsed active node '${ACTIVE_NODE}': server=${NODE_SERVER}, port=${NODE_PORT}${NODE_TYPE:+, type=${NODE_TYPE}}${NODE_NET:+, network=${NODE_NET}}"
    if [[ "$NODE_NET" == "grpc" && -z "$NODE_GRPC_SVC" ]]; then
      warn "Node '${ACTIVE_NODE}' uses network=grpc with empty grpc-service-name"
    fi
  fi
else
  warn "Could not parse active node '${ACTIVE_NODE:-unknown}' metadata from ${MIHOMO_NODES_FILE}"
fi

if [[ "$SKIP_NETWORK" -eq 1 ]]; then
  info "Skipping live network probes (--offline)"
else
  # 4a. Layer 1: Node server TCP reachability (UDP protocols verified at Layer 2)
  if [[ -n "$NODE_SERVER" && -n "$NODE_PORT" && "$NODE_SERVER" != YOUR_* ]] && has_cmd python3; then
    if [[ "$NODE_TYPE" =~ ^(hysteria|hysteria2|tuic|wireguard)$ ]]; then
      info "Layer 1 TCP probe skipped for UDP protocol '${NODE_TYPE}' (verified via Layer 2 mihomo handshake)"
    else
      TCP_RES="$(python3 - "$NODE_SERVER" "$NODE_PORT" <<'PY'
import ipaddress, json, socket, sys, time, urllib.parse, urllib.request

host, port = sys.argv[1], int(sys.argv[2])
fake_net = ipaddress.ip_network("198.18.0.0/15")

def is_ipv4(val):
    try:
        ipaddress.IPv4Address(val)
        return True
    except ValueError:
        return False

def resolve_direct_doh(name):
    # Direct IP HTTPS DoH bypasses mihomo TUN any:53 Fake-IP hijack via MATCH,DIRECT
    url = f"https://223.5.5.5/resolve?name={urllib.parse.quote(name)}&type=1"
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    req = urllib.request.Request(url, headers={"Accept": "application/dns-json"})
    with opener.open(req, timeout=3) as resp:
        data = json.loads(resp.read().decode("utf-8", errors="ignore"))
    for ans in (data.get("Answer") or []):
        if ans.get("type") == 1 and is_ipv4(ans.get("data", "")):
            return ans["data"]
    return ""

try:
    mode = "direct"
    if is_ipv4(host):
        ip = host
    else:
        infos = socket.getaddrinfo(host, port, socket.AF_INET, socket.SOCK_STREAM)
        ip = infos[0][4][0]
        if ipaddress.IPv4Address(ip) in fake_net:
            real_ip = ""
            try:
                real_ip = resolve_direct_doh(host)
            except Exception:
                real_ip = ""
            if real_ip and ipaddress.IPv4Address(real_ip) not in fake_net:
                ip = real_ip
                mode = "direct_doh"
            else:
                mode = "fake_ip"
    t0 = time.monotonic()
    s = socket.create_connection((ip, port), timeout=5)
    ms = int((time.monotonic() - t0) * 1000)
    s.close()
    print(f"OK {ip} {ms} {mode}")
except Exception as e:
    print(f"ERR {e}")
PY
)"
      if [[ "$TCP_RES" == OK* ]]; then
        read -r _ RESOLVED_IP TCP_MS TCP_MODE <<< "$TCP_RES"
        if [[ "$TCP_MODE" == "direct_doh" ]]; then
          pass "Layer 1 (Node Server TCP Reachability): ${NODE_SERVER} (${RESOLVED_IP}:${NODE_PORT}, real IP via direct DoH) reachable in ${TCP_MS} ms"
        elif [[ "$TCP_MODE" == "fake_ip" ]]; then
          pass "Layer 1 (Node Server TCP Reachability): ${NODE_SERVER} (${RESOLVED_IP}:${NODE_PORT}, via TUN Fake-IP; direct DNS hijacked by any:53) reachable in ${TCP_MS} ms"
        else
          pass "Layer 1 (Node Server TCP Reachability): ${NODE_SERVER} (${RESOLVED_IP}:${NODE_PORT}) reachable in ${TCP_MS} ms"
        fi
      else
        fail "Layer 1 (Node Server TCP Reachability): ${NODE_SERVER}:${NODE_PORT} failed (${TCP_RES#ERR })"
      fi
    fi
  fi

  if has_cmd curl; then
    # 4b. Layer 2: mihomo protocol handshake via controller API
    # Mihomo v1.19.29+ exposes proxy-provider nodes under /providers/proxies/{provider}/{node}/healthcheck
    # instead of top-level /proxies/{node}/delay.
    if [[ -n "$ACTIVE_NODE" ]]; then
      ENC_NODE="$(python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$ACTIVE_NODE" 2>/dev/null || echo "$ACTIVE_NODE")"
      ENC_PROV="$(python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$PROXY_PROVIDER_NAME" 2>/dev/null || echo "$PROXY_PROVIDER_NAME")"
      TEST_URL_ENC="https%3A%2F%2Fwww.gstatic.com%2Fgenerate_204"
      DELAY_JSON=""
      DELAY_SRC=""

      # Try configured proxy-provider healthcheck endpoint first
      DELAY_JSON="$(mihomo_api "/providers/proxies/${ENC_PROV}/${ENC_NODE}/healthcheck?timeout=5000&url=${TEST_URL_ENC}" 6)"
      DELAY_SRC="provider:${PROXY_PROVIDER_NAME}"

      # If 404/not found, auto-discover which proxy-provider owns ACTIVE_NODE
      if ! echo "$DELAY_JSON" | grep -q '"delay"' && has_cmd python3; then
        ALL_PROVS_JSON="$(mihomo_api "/providers/proxies" 5)"
        FOUND_PROV="$(python3 - "$ALL_PROVS_JSON" "$ACTIVE_NODE" <<'PY'
import json, sys
try:
    data = json.loads(sys.argv[1])
    target = sys.argv[2]
    for pname, pobj in (data.get("providers") or {}).items():
        for p in (pobj.get("proxies") or []):
            if p.get("name") == target:
                print(pname)
                sys.exit(0)
except Exception:
    pass
PY
)"
        if [[ -n "$FOUND_PROV" && "$FOUND_PROV" != "$PROXY_PROVIDER_NAME" ]]; then
          ENC_FOUND_PROV="$(python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$FOUND_PROV" 2>/dev/null || echo "$FOUND_PROV")"
          DELAY_JSON="$(mihomo_api "/providers/proxies/${ENC_FOUND_PROV}/${ENC_NODE}/healthcheck?timeout=5000&url=${TEST_URL_ENC}" 6)"
          DELAY_SRC="provider:${FOUND_PROV}"
        fi
      fi

      # Fallback to top-level /proxies/{node}/delay (for inline/top-level proxies)
      if ! echo "$DELAY_JSON" | grep -q '"delay"'; then
        ALT_DELAY_JSON="$(mihomo_api "/proxies/${ENC_NODE}/delay?timeout=5000&url=${TEST_URL_ENC}" 6)"
        if echo "$ALT_DELAY_JSON" | grep -q '"delay"'; then
          DELAY_JSON="$ALT_DELAY_JSON"
          DELAY_SRC="proxies"
        fi
      fi

      if echo "$DELAY_JSON" | grep -q '"delay"'; then
        DELAY_MS="$(echo "$DELAY_JSON" | grep -oE '"delay":[0-9]+' | cut -d: -f2)"
        pass "Layer 2 (mihomo Protocol Handshake '${ACTIVE_NODE}' via ${DELAY_SRC}): ${DELAY_MS} ms"
      else
        fail "Layer 2 (mihomo Protocol Handshake '${ACTIVE_NODE}') failed (resp: ${DELAY_JSON:-empty})"
      fi
    else
      fail "Layer 2 handshake skipped: no active node detected in '${PROXY_GROUP_NAME}'"
    fi

    # 4c. Isolated DIRECT default route probe
    DIRECT_RAW="$(direct_curl -sS --max-time 8 https://myip.ipip.net 2>/dev/null | tr -d '\r\n' || true)"
    if [[ -n "$DIRECT_RAW" ]]; then
      DIRECT_IP="$(echo "$DIRECT_RAW" | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' | head -n1 || true)"
      pass "DIRECT default route (env-stripped): ${DIRECT_RAW}"
    else
      warn "DIRECT probe to myip.ipip.net failed or timed out"
    fi

    # 4d. Local HTTP proxy egress geolocation + WSL2 UTC clock drift check
    PROXY_HDR_FILE="$(mktemp)"
    CLEANUP_FILES+=("$PROXY_HDR_FILE")
    PROXY_JSON="$(proxy_curl -s -D "$PROXY_HDR_FILE" --max-time 8 https://ipinfo.io/json 2>/dev/null || true)"
    REMOTE_DATE="$(grep -i '^date:' "$PROXY_HDR_FILE" | head -n1 | cut -d: -f2- | tr -d '\r\n')"
    rm -f "$PROXY_HDR_FILE"

    if [[ -n "$REMOTE_DATE" ]] && has_cmd python3; then
      DRIFT_SEC="$(python3 - "$REMOTE_DATE" <<'PY'
import email.utils, sys, time
try:
    dt = email.utils.parsedate_to_datetime(sys.argv[1].strip())
    print(int(abs(time.time() - dt.timestamp())))
except Exception:
    print("ERR")
PY
)"
      if [[ "$DRIFT_SEC" =~ ^[0-9]+$ ]]; then
        if [[ "$DRIFT_SEC" -le 30 ]]; then
          pass "WSL2 UTC system clock accurate (drift: ${DRIFT_SEC}s)"
        else
          fail "WSL2 UTC clock drifted by ${DRIFT_SEC}s (sync Win11 time and run 'wsl --shutdown')"
        fi
      fi
    fi

    if [[ -n "$PROXY_JSON" ]] && has_cmd python3; then
      read -r EXIT_IP EXIT_COUNTRY EXIT_REGION EXIT_CITY EXIT_TZ EXIT_ORG < <(python3 - "$PROXY_JSON" <<'PY'
import json, sys
try:
    d = json.loads(sys.argv[1])
    print(
        d.get("ip", "N/A"),
        d.get("country", "N/A"),
        d.get("region", "N/A").replace(" ", "_"),
        d.get("city", "N/A").replace(" ", "_"),
        d.get("timezone", "N/A"),
        d.get("org", "N/A").replace(" ", "_")
    )
except Exception:
    print("ERR ERR ERR ERR ERR ERR")
PY
)
      if [[ -n "$EXPECTED_COUNTRY" ]]; then
        if [[ "$EXIT_COUNTRY" == "$EXPECTED_COUNTRY" ]]; then
          pass "Local HTTP proxy (${MIHOMO_PROXY_URL}) exit=${EXIT_COUNTRY}: IP=${EXIT_IP}, ${EXIT_CITY}/${EXIT_REGION}, TZ=${EXIT_TZ}, ORG=${EXIT_ORG}"
        else
          fail "Local HTTP proxy exit country='${EXIT_COUNTRY}' (expected '${EXPECTED_COUNTRY}'): IP=${EXIT_IP}, ORG=${EXIT_ORG}"
        fi
      else
        if [[ -n "$EXIT_COUNTRY" && "$EXIT_COUNTRY" != "CN" && "$EXIT_COUNTRY" != "N/A" && "$EXIT_COUNTRY" != "ERR" ]]; then
          pass "Local HTTP proxy (${MIHOMO_PROXY_URL}) overseas exit=${EXIT_COUNTRY}: IP=${EXIT_IP}, ${EXIT_CITY}/${EXIT_REGION}, TZ=${EXIT_TZ}, ORG=${EXIT_ORG}"
        else
          fail "Local HTTP proxy exit country='${EXIT_COUNTRY}' (expected non-CN overseas exit): IP=${EXIT_IP}, ORG=${EXIT_ORG}"
        fi
      fi

      if [[ -n "$DIRECT_IP" && -n "$EXIT_IP" && "$EXIT_IP" != "N/A" ]]; then
        if [[ "$DIRECT_IP" != "$EXIT_IP" ]]; then
          pass "Split-route confirmed: DIRECT IP (${DIRECT_IP}) != Proxy IP (${EXIT_IP})"
        else
          fail "Split-route broken: DIRECT IP (${DIRECT_IP}) == Proxy IP (${EXIT_IP})"
        fi
      fi
    else
      fail "Failed to query https://ipinfo.io/json via local HTTP proxy ${MIHOMO_PROXY_URL}"
    fi

    # Cross-check system & shell TZ against live proxy exit IP timezone (region-agnostic)
    if [[ -n "$EXIT_TZ" && "$EXIT_TZ" != "N/A" && "$EXIT_TZ" != "ERR" ]]; then
      if [[ "$SYS_TZ" == "$EXIT_TZ" ]]; then
        pass "System timezone (${SYS_TZ}) matches proxy exit timezone (${EXIT_TZ})"
      else
        warn "Timezone mismatch: System=${SYS_TZ} vs Proxy Exit=${EXIT_TZ}"
      fi
    fi
    TARGET_TZ_HINT="${EXIT_TZ:-$SYS_TZ}"
    [[ -z "$TARGET_TZ_HINT" || "$TARGET_TZ_HINT" == "N/A" || "$TARGET_TZ_HINT" == "ERR" || "$TARGET_TZ_HINT" == "unknown" ]] && TARGET_TZ_HINT="America/Los_Angeles"
    if [[ -n "${TZ:-}" && "${TZ}" == "$SYS_TZ" ]] && ! is_cn_mainland_tz "${TZ}"; then
      pass "Shell TZ env var matches system timezone (${TZ})"
    else
      warn "Shell TZ env var is '${TZ:-unset}' (expected '${TARGET_TZ_HINT}')"
    fi

    # 4e. Layered DNS verification (Fake-IP TUN hijack + fake-ip-filter + AAAA suppression)
    if has_cmd python3; then
      DNS_REPORT="$(python3 - <<'PY'
import socket

def res(host, fam):
    try:
        infos = socket.getaddrinfo(host, 443, fam, socket.SOCK_STREAM)
        return sorted(set(i[4][0] for i in infos))
    except Exception:
        return []

print("LOCALHOST_V4=" + ",".join(res("localhost", socket.AF_INET)))
print("TARGET_V4=" + ",".join(res("chatgpt.com", socket.AF_INET)))
print("TARGET_V6=" + ",".join(res("chatgpt.com", socket.AF_INET6)))
print("DIRECT_MIRROR_V4=" + ",".join(res("mirrors.tuna.tsinghua.edu.cn", socket.AF_INET)))
PY
)"
      LH_V4="$(echo "$DNS_REPORT" | awk -F= '$1=="LOCALHOST_V4"{print $2}')"
      TARGET_V4="$(echo "$DNS_REPORT" | awk -F= '$1=="TARGET_V4"{print $2}')"
      TARGET_V6="$(echo "$DNS_REPORT" | awk -F= '$1=="TARGET_V6"{print $2}')"
      MIR_V4="$(echo "$DNS_REPORT" | awk -F= '$1=="DIRECT_MIRROR_V4"{print $2}')"

      if [[ "$LH_V4" == *"127.0.0.1"* ]]; then
        pass "DNS fake-ip-filter OK: localhost -> ${LH_V4}"
      else
        fail "DNS localhost resolved to '${LH_V4:-empty}' (expected 127.0.0.1)"
      fi
      if [[ "$TARGET_V4" == 198.18.* ]]; then
        pass "DNS TUN Fake-IP hijack active: chatgpt.com -> ${TARGET_V4}"
      elif [[ -n "$TARGET_V4" ]]; then
        warn "DNS chatgpt.com resolved to non-Fake-IP (${TARGET_V4})"
      else
        fail "DNS lookup for chatgpt.com returned empty"
      fi
      if [[ -z "$TARGET_V6" ]]; then
        pass "DNS AAAA suppression OK: chatgpt.com returned no IPv6 addresses"
      else
        fail "DNS AAAA leak risk: chatgpt.com returned IPv6 (${TARGET_V6})"
      fi
      if [[ -n "$MIR_V4" ]]; then
        pass "DNS lookup for domestic mirror (mirrors.tuna.tsinghua.edu.cn) -> ${MIR_V4}"
      else
        warn "DNS lookup failed for mirrors.tuna.tsinghua.edu.cn"
      fi
    fi

    # 4f. Supplementary IPv6 egress test
    if direct_curl -6 -s --max-time 3 https://ifconfig.co >/dev/null 2>&1; then
      fail "Supplementary IPv6 egress test SUCCEEDED (active IPv6 leak)"
    else
      pass "Supplementary IPv6 egress test blocked"
    fi

    # 4g. Target domains reachability via local HTTP proxy
    for domain in chatgpt.com claude.ai gemini.google.com grok.com; do
      HTTP_CODE="$(proxy_curl -s -o /dev/null -w '%{http_code}' --max-time 8 "https://${domain}" 2>/dev/null || true)"
      HTTP_CODE="${HTTP_CODE:-000}"
      if [[ "$HTTP_CODE" =~ ^(200|301|302|307|308)$ ]]; then
        pass "Target domain reachable via proxy (HTTP ${HTTP_CODE}): https://${domain}"
      elif [[ "$HTTP_CODE" == "403" ]]; then
        info "Network reached https://${domain} via proxy (HTTP 403: bot challenge; verify interactively in Chrome/CLI)"
      else
        warn "Reachability check for https://${domain} via proxy returned HTTP ${HTTP_CODE}"
      fi
    done

    # 4h. Live routing verification via mihomo /connections API
    CONN_JSON="$(mihomo_api "/connections" 5)"
    if [[ -n "$CONN_JSON" ]] && has_cmd python3; then
      CONN_SUMMARY="$(python3 - "$CONN_JSON" "$PROXY_GROUP_NAME" "$ACTIVE_NODE" "$HTTP_INBOUND_NAME" <<'PY'
import json, sys
try:
    data = json.loads(sys.argv[1])
except Exception:
    print("PARSE_ERR"); sys.exit(0)
group, node, http_in = sys.argv[2], sys.argv[3], sys.argv[4]
valid_targets = {t for t in (group, node) if t}
conns = data.get("connections") or []
chrome_ok = chrome_direct = http_in_ok = 0
for c in conns:
    meta = c.get("metadata") or {}
    chains = set(c.get("chains") or [])
    proc = (meta.get("process") or "").lower()
    in_name = meta.get("inboundName") or ""
    if "chrome" in proc:
        if chains & valid_targets: chrome_ok += 1
        elif "DIRECT" in chains: chrome_direct += 1
    if in_name == http_in and (chains & valid_targets):
        http_in_ok += 1
print(f"TOTAL={len(conns)} CHROME_PROXY={chrome_ok} CHROME_DIRECT={chrome_direct} HTTP_IN_PROXY={http_in_ok}")
PY
)"
      if [[ "$CONN_SUMMARY" != "PARSE_ERR" ]]; then
        eval "$CONN_SUMMARY"
        if [[ "${CHROME_DIRECT:-0}" -gt 0 ]]; then
          fail "Live /connections check: detected ${CHROME_DIRECT} Chrome connection(s) routed to DIRECT instead of ${PROXY_GROUP_NAME}"
        elif [[ "${CHROME_PROXY:-0}" -gt 0 ]]; then
          pass "Live /connections check: confirmed ${CHROME_PROXY} active Chrome connection(s) routed via ${PROXY_GROUP_NAME} (${ACTIVE_NODE})"
        else
          info "Live /connections check: ${TOTAL:-0} active conn(s), no active Chrome traffic right now (open WSL Chrome and re-run to verify)"
        fi
      fi
    fi
  else
    fail "curl is not installed; cannot run live network probes"
  fi
fi

# ==============================================================================
# SUMMARY & MANUAL VERIFICATION BOUNDARY
# ==============================================================================
section "Summary (Separated by Verification Layer)"
echo -e "Phase A (Local Config & Static):  PASS=${C_GREEN}${CFG_PASS}${C_RESET} | WARN=${C_YELLOW}${CFG_WARN}${C_RESET} | FAIL=${C_RED}${CFG_FAIL}${C_RESET}"
echo -e "Phase B (Live Network & Routing): PASS=${C_GREEN}${NET_PASS}${C_RESET} | WARN=${C_YELLOW}${NET_WARN}${C_RESET} | FAIL=${C_RED}${NET_FAIL}${C_RESET}"
echo -e "Informational Notices:            INFO=${C_BLUE}${INFO_CNT}${C_RESET}"
echo ""
echo "Required Manual Checks (cannot be proven solely from a shell probe):"
echo "  1. Win11 WSL   -> Verify %USERPROFILE%\\.wslconfig (no .txt suffix, kernelCommandLine=ipv6.disable=1)"
echo "  2. WSL Chrome  -> chrome://policy (confirm all 4 anti-leak policies show Status: OK)"
echo "  3. WSL Chrome  -> https://ipleak.net, https://cleanip.io & https://ping0.cc (Proxy exit IP/DNS & WebRTC, no CN leak)"
echo "  4. Claude Web  -> https://claude.ai/settings/data-privacy-controls (confirm Location metadata is off if present)"
echo "  5. WSL Shell   -> xdg-open 'https://ipinfo.io' (confirm WSL Linux Chrome opens, not Win11 browser)"
echo "  6. Win11 Host  -> PowerShell 'Get-NetTCPConnection -State Listen' (v2rayN on 127.0.0.1 only, TUN OFF)"
echo "  7. VMware U22  -> Confirm default gateway, DNS lookup, and HTTPS connectivity unaffected"

TOTAL_FAIL=$((CFG_FAIL + NET_FAIL))
[[ "$TOTAL_FAIL" -eq 0 ]] && exit 0 || exit 1
