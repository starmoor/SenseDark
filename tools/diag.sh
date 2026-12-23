#!/usr/bin/env bash
# SenseDark (iOS) 一键真机诊断脚本
# 用法：在 ios/ 目录下执行 bash tools/diag.sh [--json]
# 依赖：../../../tools/phone-ssh.py（自动探测 USB -> WiFi -> Tailscale）

set -euo pipefail

JSON_MODE=0
if [ "${1:-}" = "--json" ]; then
    JSON_MODE=1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PHONE_SSH="${PHONE_SSH:-$SCRIPT_DIR/../../../tools/phone-ssh.py}"

if [ ! -f "$PHONE_SSH" ]; then
    if [ "$JSON_MODE" -eq 1 ]; then
        printf '{"error":"missing_phone_ssh","path":"%s"}\n' "$PHONE_SSH" >&2
    else
        echo "ERROR: 未找到 $PHONE_SSH" >&2
    fi
    exit 1
fi

if [ "$JSON_MODE" -eq 1 ]; then
    RAW="$(python3 "$PHONE_SSH" "sh -s" <<'EOF'
SB_PID=$(pidof SpringBoard 2>/dev/null | awk '{print $1}' || pgrep -x SpringBoard 2>/dev/null | head -n1 || true)
PREF_PID=$(pidof Preferences 2>/dev/null | awk '{print $1}' || pgrep -x Preferences 2>/dev/null | head -n1 || true)
NOTIFY=$(command -v notifyctl || command -v notifyutil || true)
LUX_RAW=""
STATE_RAW=""
if [ -n "$NOTIFY" ]; then
    "$NOTIFY" -p com.starmoor.sensedark.diag.dump 2>/dev/null || true
    sleep 0.8
    LUX_RAW=$("$NOTIFY" -g com.starmoor.sensedark.lux 2>/dev/null | awk '{print $NF}' || true)
    STATE_RAW=$("$NOTIFY" -g com.starmoor.sensedark.state 2>/dev/null | awk '{print $NF}' || true)
fi

pick_b64() {
    for p in "$@"; do
        if [ -f "$p" ]; then
            base64 "$p" | tr -d '\r\n'
            return 0
        fi
    done
    return 0
}

DEBUG_B64=$(pick_b64 /var/mobile/Library/Preferences/com.starmoor.sensedark.debug.plist /rootfs/var/mobile/Library/Preferences/com.starmoor.sensedark.debug.plist)
PREFS_B64=$(pick_b64 /var/mobile/Library/Preferences/com.starmoor.sensedark.plist /rootfs/var/mobile/Library/Preferences/com.starmoor.sensedark.plist)

printf 'SB_PID=%s\nPREF_PID=%s\nNOTIFY=%s\nLUX_RAW=%s\nSTATE_RAW=%s\nDEBUG_B64=%s\nPREFS_B64=%s\n' \
    "$SB_PID" "$PREF_PID" "$NOTIFY" "$LUX_RAW" "$STATE_RAW" "$DEBUG_B64" "$PREFS_B64"
EOF
)"
    python3 - "$RAW" <<'PY'
import base64, json, plistlib, sys

kv = {}
for line in sys.argv[1].splitlines():
    if "=" in line:
        k, v = line.split("=", 1)
        kv[k] = v.strip()

def to_int(val):
    try:
        return int(val)
    except Exception:
        return None

def decode_plist(b64):
    if not b64:
        return None
    try:
        return plistlib.loads(base64.b64decode(b64))
    except Exception as e:
        return {"_error": str(e)}

debug_dict = decode_plist(kv.get("DEBUG_B64", ""))
prefs_dict = decode_plist(kv.get("PREFS_B64", ""))
snapshot = debug_dict.get("~snapshot") if isinstance(debug_dict, dict) else None
lux_raw = to_int(kv.get("LUX_RAW", ""))
state_raw = to_int(kv.get("STATE_RAW", ""))

out = {
    "springboardPid": to_int(kv.get("SB_PID", "")),
    "preferencesPid": to_int(kv.get("PREF_PID", "")),
    "notifyTool": kv.get("NOTIFY") or None,
    "notifyLux": (lux_raw - 1) if (lux_raw is not None and lux_raw > 0) else None,
    "notifyStateRaw": state_raw,
    "snapshot": snapshot,
    "prefs": prefs_dict,
}
print(json.dumps(out, ensure_ascii=False, indent=2, default=str))
sys.exit(0 if snapshot is not None else 2)
PY
    exit $?
fi

python3 "$PHONE_SSH" "sh -s" <<'EOF'
echo "=== 1. 进程与产物检查 ==="
SB_PID=$(pidof SpringBoard 2>/dev/null | awk '{print $1}' || pgrep -x SpringBoard 2>/dev/null | head -n1 || true)
PREF_PID=$(pidof Preferences 2>/dev/null | awk '{print $1}' || pgrep -x Preferences 2>/dev/null | head -n1 || true)
echo "SpringBoard PID: ${SB_PID:-N/A}"
echo "Preferences PID: ${PREF_PID:-N/A}"

for rel in /usr/lib/TweakInject/SenseDark.dylib /usr/lib/TweakInject/SenseDarkSettings.dylib; do
    p="$rel"
    if command -v jbroot >/dev/null 2>&1; then
        p="$(jbroot "$rel")"
    elif [ -e "/var/jb$rel" ]; then
        p="/var/jb$rel"
    fi
    ls -lh "$p" 2>/dev/null || echo "MISSING: $p"
done

echo ""
echo "=== 2. 实时 Notify State ==="
NOTIFY=$(command -v notifyctl || command -v notifyutil || true)
if [ -n "$NOTIFY" ]; then
    "$NOTIFY" -g com.starmoor.sensedark.lux 2>/dev/null || true
    "$NOTIFY" -g com.starmoor.sensedark.state 2>/dev/null || true
    echo "--- 触发按需快照 (com.starmoor.sensedark.diag.dump) ---"
    "$NOTIFY" -p com.starmoor.sensedark.diag.dump 2>/dev/null || true
    sleep 0.8
else
    echo "notifyctl/notifyutil 不可用，跳过实时状态读取与快照触发"
fi

echo ""
echo "=== 3. SpringBoard 状态机快照 (~snapshot) ==="
DEBUG_PLIST="/var/mobile/Library/Preferences/com.starmoor.sensedark.debug.plist"
[ -f "$DEBUG_PLIST" ] || DEBUG_PLIST="/rootfs/var/mobile/Library/Preferences/com.starmoor.sensedark.debug.plist"
if [ -f "$DEBUG_PLIST" ]; then
    if command -v plutil >/dev/null 2>&1; then
        plutil -key "~snapshot" "$DEBUG_PLIST" 2>/dev/null || plutil -p "$DEBUG_PLIST" 2>/dev/null | tail -n 40
    else
        echo "plutil 不可用，文件存在：$DEBUG_PLIST"
    fi
else
    echo "未找到快照文件（插件可能未加载或未响应 diag.dump）：$DEBUG_PLIST"
fi

echo ""
echo "=== 4. 用户偏好真值 (com.starmoor.sensedark) ==="
PREFS_PLIST="/var/mobile/Library/Preferences/com.starmoor.sensedark.plist"
[ -f "$PREFS_PLIST" ] || PREFS_PLIST="/rootfs/var/mobile/Library/Preferences/com.starmoor.sensedark.plist"
if [ -f "$PREFS_PLIST" ]; then
    if command -v plutil >/dev/null 2>&1; then
        plutil -p "$PREFS_PLIST" 2>/dev/null || cat "$PREFS_PLIST"
    else
        echo "plutil 不可用，文件存在：$PREFS_PLIST"
    fi
else
    echo "尚未生成偏好文件（使用默认值）：$PREFS_PLIST"
fi
EOF
