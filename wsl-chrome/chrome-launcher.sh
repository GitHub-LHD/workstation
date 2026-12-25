#!/usr/bin/env bash
set -euo pipefail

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

data_dir="${XDG_CONFIG_HOME:-$HOME/.config}/google-chrome"
args=("$@")
i=0
while [ "$i" -lt "${#args[@]}" ]; do
  arg="${args[$i]}"
  case "$arg" in
    --) break ;;
    --user-data-dir=*) data_dir="${arg#--user-data-dir=}" ;;
    --user-data-dir)
      if [ $((i + 1)) -lt "${#args[@]}" ]; then
        i=$((i + 1))
        data_dir="${args[$i]}"
      fi
      ;;
  esac
  i=$((i + 1))
done

[ -n "$data_dir" ] && ensure_chrome_custom_frame "$data_dir"
setsid -f /usr/bin/google-chrome "$@" </dev/null >/dev/null 2>&1
