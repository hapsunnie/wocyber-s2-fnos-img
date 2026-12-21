#!/bin/sh
# s2-thermal-cap-guard.sh —— 热降频 fail-safe（2026-12-21）
# 背景：85℃ passive 无 cpufreq cooling device，降频由 s2-fan-hdd.sh 的 cap_apply
# 在用户态用 scaling_max_freq 实现。若该引擎的 timer 停掉，限频会残留不还。
# 本脚本由 s2-thermal-cap-guard.timer 周期拉起：引擎心跳陈旧且当前 max_freq
# 低于 cpuinfo_max_freq 时，把上限还回去。
set -u
POLICY="${POLICY:-/sys/devices/system/cpu/cpufreq/policy0}"
MAXF="$POLICY/scaling_max_freq"
TOP="$POLICY/cpuinfo_max_freq"
ALIVE="${ALIVE:-/run/s2-fan-hdd.alive}"
CAPF="${CAPF:-/run/s2-fan-hdd.capfreq}"
TIMEOUT="${TIMEOUT:-90}"
LOG="${LOG:-/var/log/s2-thermal-cap.log}"

log() {
    printf '%s %s\n' "$(date '+%F %T')" "$*" >> "$LOG" 2>/dev/null || true
    logger -t s2-thermal-cap "$*" 2>/dev/null || true
}

[ -w "$MAXF" ] || exit 0
cur=$(cat "$MAXF" 2>/dev/null) || exit 0
top=$(cat "$TOP" 2>/dev/null) || exit 0
case "$cur$top" in ''|*[!0-9]*) exit 0 ;; esac

if [ "${1:-}" = "restore" ]; then
    if [ "$cur" -lt "$top" ]; then
        printf '%s\n' "$top" > "$MAXF" && rm -f "$CAPF"
        log "手动恢复 max_freq ${cur} -> ${top}"
    fi
    exit 0
fi

[ "$cur" -lt "$top" ] || exit 0        # 未被限频，什么都不做

if [ -f "$ALIVE" ]; then
    age=$(( $(date +%s) - $(stat -c %Y "$ALIVE" 2>/dev/null || echo 0) ))
else
    age=999999                          # 引擎从没跑过
fi
[ "$age" -lt "$TIMEOUT" ] && exit 0     # 引擎还活着，交给它自己

if printf '%s\n' "$top" > "$MAXF" 2>/dev/null; then
    rm -f "$CAPF"
    log "引擎心跳陈旧 ${age}s，恢复 max_freq ${cur} -> ${top}"
fi
exit 0
