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
PHONE_SSH="$SCRIPT_DIR/../../../tools/phone-ssh.py"

if [ ! -f "$PHONE_SSH" ]; then
    echo "ERROR: 未找到 $PHONE_SSH" >&2
    exit 1
fi

if [ "$JSON_MODE" -eq 1 ]; then
    python3 "$PHONE_SSH" "sh -s" <<'EOF'
SB_PID=$(pidof SpringBoard 2>/dev/null || pgrep -x SpringBoard 2>/dev/null | head -n1 || true)
PREF_PID=$(pidof Preferences 2>/dev/null || pgrep -x Preferences 2>/dev/null | head -n1 || true)
LUX_RAW=""
STATE_RAW=""
if command -v notifyutil >/dev/null 2>&1; then
    notifyutil -p com.starmoor.sensedark.diag.dump 2>/dev/null || true
    sleep 1
    LUX_RAW=$(notifyutil -g com.starmoor.sensedark.lux 2>/dev/null | awk '{print $NF}' || true)
    STATE_RAW=$(notifyutil -g com.starmoor.sensedark.state 2>/dev/null | awk '{print $NF}' || true)
fi
SNAP_JSON="null"
PREFS_JSON="null"
DEBUG_PLIST="/var/mobile/Library/Preferences/com.starmoor.sensedark.debug.plist"
PREFS_PLIST="/var/mobile/Library/Preferences/com.starmoor.sensedark.plist"
if command -v plutil >/dev/null 2>&1; then
    [ -f "$DEBUG_PLIST" ] && SNAP_JSON=$(plutil -convert json -o - "$DEBUG_PLIST" 2>/dev/null || echo "null")
    [ -f "$PREFS_PLIST" ] && PREFS_JSON=$(plutil -convert json -o - "$PREFS_PLIST" 2>/dev/null || echo "null")
fi
printf '{"springboardPid":%s,"preferencesPid":%s,"notifyLuxRaw":%s,"notifyStateRaw":%s,"debugPlist":%s,"prefsPlist":%s}\n' \
    "${SB_PID:-null}" "${PREF_PID:-null}" "${LUX_RAW:-null}" "${STATE_RAW:-null}" "$SNAP_JSON" "$PREFS_JSON"
EOF
    exit 0
fi

python3 "$PHONE_SSH" "sh -s" <<'EOF'
echo "=== 1. 进程与产物检查 ==="
SB_PID=$(pidof SpringBoard 2>/dev/null || pgrep -x SpringBoard 2>/dev/null | head -n1 || true)
PREF_PID=$(pidof Preferences 2>/dev/null || pgrep -x Preferences 2>/dev/null | head -n1 || true)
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
if command -v notifyutil >/dev/null 2>&1; then
    notifyutil -g com.starmoor.sensedark.lux 2>/dev/null || true
    notifyutil -g com.starmoor.sensedark.state 2>/dev/null || true
    echo "--- 触发按需快照 (com.starmoor.sensedark.diag.dump) ---"
    notifyutil -p com.starmoor.sensedark.diag.dump 2>/dev/null || true
    sleep 1
else
    echo "notifyutil 不可用，跳过实时状态读取与快照触发"
fi

echo ""
echo "=== 3. SpringBoard 状态机快照 (~snapshot) ==="
DEBUG_PLIST="/var/mobile/Library/Preferences/com.starmoor.sensedark.debug.plist"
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
