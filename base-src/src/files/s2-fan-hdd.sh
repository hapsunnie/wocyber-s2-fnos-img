#!/bin/sh
# s2-fan-hdd.sh —— S2 HDD+SoC 简化温控（由 S2风扇温控包安装，勿手改）
# 采样周期由 s2-fan-hdd.timer 决定（默认 5 s）。只写 pwm-fan 的 cur_state，
# 不碰 dtb、不碰内核驱动、不改任何 trip 点；接管时只把绑了本风扇的 zone
# 的 mode 置 disabled（1.2.1，GOV_HOLD=1），保证同一时刻只有一个写者。
# 1.2.2：state 里的 (档, 阈值) 若不在当前 HDD_CURVE 里（用户改过 conf），丢弃回差沿用。
#   1.2.1 及以前，改 conf 后老阈值仍参与回差判定，盘温卡在 老阈值-HYST 之上时风扇
#   会一直停在旧档，新曲线等于不生效。现在曲线一变即重算，无需人工删 /run 的 state。
# 1.0.9：锚点与 dtb 的 trips 对齐（62 ℃ 起转 / 70 ℃ 50% / 75 ℃ 88% / 80 ℃ 全速），两条控制路径
#   同一组温度点；SoC 侧增加 SOC_HYST 回差（state 追加第三列存 SoC 档位），
#   SOC_HYST=0 时退化为纯阶梯，即 1.0.8 及以前的行为。
set -u
CONF="${S2FAN_CONF:-/etc/s2-fan-hdd.conf}"
[ -f "$CONF" ] && . "$CONF"

SOC_CURVE="${SOC_CURVE:-62000:1 70000:2 75000:4 80000:5}"
SOC_HYST="${SOC_HYST:-2000}"
HDD_CURVE="${HDD_CURVE:-45000:2 50000:3 55000:5}"
HDD_HYST="${HDD_HYST:-2000}"
HDD_ONLY_ROTATIONAL="${HDD_ONLY_ROTATIONAL:-1}"
HDD_ONLY_SATA="${HDD_ONLY_SATA:-1}"
HDD_NO_WAKE="${HDD_NO_WAKE:-1}"
HDD_SMART_FALLBACK="${HDD_SMART_FALLBACK:-1}"
STATE="${STATE:-/run/s2-fan-hdd.state}"
LOG="${LOG:-/var/log/s2-fan-hdd.log}"
HWCTL_CONF="${HWCTL_CONF:-/etc/s2hwctl/fan.conf}"    # 硬件管家风扇策略锚点（只读）
HWCTL_STATUS="${HWCTL_STATUS:-/var/lib/s2hwctl/fan-status}"  # 管家守护每拍写的实时快照
DEFER_TO_HWCTL="${DEFER_TO_HWCTL:-1}"                # 1 = 管家接管时让位
GOV_HOLD="${GOV_HOLD:-1}"                            # 1 = 接管时置 governor disabled，避免与内核双写
OWNER="${OWNER:-/run/s2-fan-hdd.owner}"              # 谁在控：hwctl / self（只用于日志去抖）

# 日志位置：/var/log 不可写则退 /run，再不可写就丢弃（绝不因日志失败影响温控）
[ -d "$(dirname "$LOG")" ] && [ -w "$(dirname "$LOG")" ] || LOG=/run/s2-fan-hdd.log
[ -d "$(dirname "$LOG")" ] && [ -w "$(dirname "$LOG")" ] || LOG=/dev/null

log() {
    printf '%s %s\n' "$(date '+%F %T')" "$*" >> "$LOG" 2>/dev/null || true
    if [ -f "$LOG" ] && [ "$(wc -c < "$LOG" 2>/dev/null || echo 0)" -gt 65536 ]; then
        tail -n 200 "$LOG" > "$LOG.tmp" 2>/dev/null && mv -f "$LOG.tmp" "$LOG" 2>/dev/null
    fi
}

# pwm-fan 的 cooling device（type 含 fan）
find_fan() {
    for d in /sys/class/thermal/cooling_device*; do
        [ -r "$d/type" ] || continue
        t=$(cat "$d/type" 2>/dev/null)
        case "$t" in
            *fan*|*Fan*|*pwm*) printf '%s\n' "$d"; return 0 ;;
        esac
    done
    return 1
}

# SoC 温度：取所有 cpu/soc/tsadc 类 zone 的最高值（毫摄氏度）
read_soc() {
    m=''
    for z in /sys/class/thermal/thermal_zone*; do
        [ -r "$z/temp" ] || continue
        t=$(cat "$z/type" 2>/dev/null)
        case "$t" in
            *cpu*|*soc*|*tsadc*|*SoC*) ;;
            *) continue ;;
        esac
        v=$(cat "$z/temp" 2>/dev/null) || continue
        case "$v" in ''|*[!0-9-]*) continue ;; esac
        [ -z "$m" ] || [ "$v" -gt "$m" ] && m=$v
    done
    printf '%s\n' "${m:-}"
}

# 盘的 ATA 电源态：hdparm -C 只查询（CHECK POWER MODE），不读扇区、不重置 spindown 计时
hdd_power() {
    command -v hdparm >/dev/null 2>&1 || { printf 'unknown\n'; return 0; }
    s=$(hdparm -C "/dev/$1" 2>/dev/null | tr 'A-Z' 'a-z')
    case "$s" in
        *sleeping*) printf 'sleeping\n' ;;
        *standby*)  printf 'standby\n' ;;
        *active*)   printf 'active\n' ;;
        *idle*)     printf 'idle\n' ;;
        *)          printf 'unknown\n' ;;
    esac
}

# 这块盘是否计入：0=计入；否则打印排除原因并返回 1
hdd_admit() {
    d="/sys/block/$1"
    [ -d "$d" ] || { printf '不存在\n'; return 1; }
    if [ "$HDD_ONLY_ROTATIONAL" = "1" ]; then
        r=$(cat "$d/queue/rotational" 2>/dev/null)
        [ "$r" = "1" ] || { printf 'SSD/非机械(rot=%s)\n' "${r:-NA}"; return 1; }
    fi
    if [ "$HDD_ONLY_SATA" = "1" ]; then
        rp=$(readlink -f "$d" 2>/dev/null)
        case "$rp" in
            *"/usb"*) printf 'USB 扩展盘\n'; return 1 ;;
            *"/ata"*) : ;;
            *)        printf '非内置 SATA 链路\n'; return 1 ;;
        esac
    fi
    return 0
}

# 硬盘温度：只机械盘 + 只内置 SATA + 待机盘不探测（见文件头「采温纪律」）
# 结果放 HDD_T（毫℃/空）与 HDD_REASON（ok / sleep / none）
read_hdd() {
    HDD_T=''
    HDD_REASON='none'
    n_all=0; n_awake=0; m=''
    for d in /sys/block/sd*; do
        [ -e "$d" ] || continue
        dev=${d##*/}
        hdd_admit "$dev" >/dev/null || continue
        n_all=$((n_all + 1))
        pw=$(hdd_power "$dev")
        case "$pw" in
            standby|sleeping)
                [ "$HDD_NO_WAKE" = "1" ] && continue ;;
        esac
        n_awake=$((n_awake + 1))
        v=''
        for f in "$d/device/hwmon/hwmon"*/temp1_input; do
            [ -r "$f" ] || continue
            x=$(cat "$f" 2>/dev/null) || continue
            case "$x" in ''|*[!0-9-]*) continue ;; esac
            [ "$x" -gt 0 ] || continue
            v=$x
            break
        done
        # 没有 hwmon 且盘醒着才用 smartctl，并强制 -n standby：盘若在待机会立刻退出，不唤醒
        if [ -z "$v" ] && [ "$HDD_SMART_FALLBACK" = "1" ] && command -v smartctl >/dev/null 2>&1; then
            y=$(smartctl -n standby -A "/dev/$dev" 2>/dev/null \
                | awk '/Temperature_Celsius|Airflow_Temperature_Cel/ {for(i=1;i<=NF;i++) if($i ~ /^[0-9]+$/) {print $i; exit}}')
            case "${y:-}" in
                ''|*[!0-9]*) : ;;
                *) v=$((y * 1000)) ;;
            esac
        fi
        [ -n "$v" ] || continue
        [ -z "$m" ] || [ "$v" -gt "$m" ] && m=$v
    done
    if [ -n "$m" ]; then
        HDD_T=$m; HDD_REASON='ok'
    elif [ "$n_all" -gt 0 ] && [ "$n_awake" -eq 0 ]; then
        HDD_REASON='sleep'      # 内置盘全在待机/休眠：盘是凉的，HDD 档应归零
    else
        HDD_REASON='none'       # 醒着但读不到传感器：沿用上次档位，不误判 0℃
    fi
}

# 曲线：温度(毫℃) >= 阈值 的最高档位
level_of() {
    temp="$1"; curve="$2"; lv=0
    for pair in $curve; do
        th=${pair%%:*}; st=${pair##*:}
        [ "$temp" -ge "$th" ] && [ "$st" -gt "$lv" ] && lv=$st
    done
    printf '%s\n' "$lv"
}

trip_of() {
    want="$1"; curve="$2"
    for pair in $curve; do
        [ "${pair##*:}" = "$want" ] && { printf '%s\n' "${pair%%:*}"; return 0; }
    done
    return 1
}

# state 里沿用下来的 (档=档位, 阈值) 是否仍属于当前曲线。
# 只要有一条对不上，就说明 conf 被换过（或曲线被改过），这对旧值不能再参与回差判定，
# 否则老的 trip-HYST 会把风扇锁在旧档 —— 1.2.2 修复点。
carry_ok() {
    lv="$1"; th="$2"
    [ "$lv" -gt 0 ] || return 1
    [ "$th" -gt 0 ] || return 1
    for pair in $HDD_CURVE; do
        [ "${pair##*:}" = "$lv" ] && [ "${pair%%:*}" = "$th" ] && return 0
    done
    return 1
}

# ---------------------------------------------------------- 硬件管家让位判定
# 管家的 MODE：native = 交回系统（新装默认）；auto = 由 s2hw-daemon 写 pwm1。
hwctl_mode() {
    [ -r "$HWCTL_CONF" ] || { printf 'none\n'; return 0; }
    m=$(sed -n 's/^[[:space:]]*MODE[[:space:]]*=[[:space:]]*//p' "$HWCTL_CONF" 2>/dev/null \
        | head -n 1 | tr -d '\r' | tr 'A-Z' 'a-z')
    printf '%s\n' "${m:-native}"
}

# 守护是否在跑：三条独立证据，任一成立即算在跑。
#   ① fan-status 快照新鲜（管家守护每拍写它，最可靠，不依赖 unit 名与进程名）
#   ② systemd 报 active
#   ③ 进程表里有 s2hw-daemon.py（锚到 .py，避免误匹配命令行里提到它的 shell）
hwctl_daemon_up() {
    if [ -r "$HWCTL_STATUS" ] && [ -n "$(find "$HWCTL_STATUS" -newermt '-25 seconds' 2>/dev/null)" ]; then
        return 0
    fi
    if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet s2hw-daemon 2>/dev/null; then
        return 0
    fi
    command -v pgrep >/dev/null 2>&1 && pgrep -f 's2hw-daemon\.py' >/dev/null 2>&1 && return 0
    return 1
}

hwctl_owns() {
    [ "$DEFER_TO_HWCTL" = "1" ] || return 1
    [ -r "$HWCTL_CONF" ] || return 1
    case "$(hwctl_mode)" in
        native|none|'') return 1 ;;
    esac
    hwctl_daemon_up
}

set_owner() {
    prev=$(cat "$OWNER" 2>/dev/null || printf '')
    [ "$prev" = "$1" ] && return 0
    printf '%s\n' "$1" > "$OWNER" 2>/dev/null || true
    case "$1" in
        hwctl) log "硬件管家接管风扇（MODE=$(hwctl_mode)），本引擎让位，不再写 cur_state" ;;
        self)  log "本引擎接管风扇（管家 $(hwctl_mode)），开始按 SoC+HDD 曲线调速" ;;
    esac
}

# ---------------------------------------------------------- governor 互斥（1.2.1）
# 只挑「冷却链路里绑了本风扇」的 zone：MODE=native 时管家会把 governor 恢复
# enabled，内核就按 dtb 的 cooling-map 自己写同一个 cur_state，两边交替写会抖。
# 这里只写 zone 的 mode（disabled），trip 点与 crit 保护一点不动；让位给管家时
# 不碰它的 governor；卸载/停用再恢复 enabled，把风扇还给内核。
gov_zones() {
    [ -n "${CD:-}" ] || CD=$(find_fan) || return 1
    want=$(basename "$CD")
    for z in /sys/class/thermal/thermal_zone*; do
        [ -d "$z" ] || continue
        for l in "$z"/cdev*; do
            [ -e "$l" ] && [ "$(basename "$(readlink -f "$l" 2>/dev/null)")" = "$want" ] \
                && { printf '%s\n' "$z"; break; }
        done
    done
}

gov_hold() {
    [ "$GOV_HOLD" = "1" ] || return 0
    changed=''
    for z in $(gov_zones 2>/dev/null); do
        [ -w "$z/mode" ] || continue
        [ "$(cat "$z/mode" 2>/dev/null)" = "disabled" ] && continue
        printf 'disabled\n' > "$z/mode" 2>/dev/null && changed="$changed $(basename "$z")"
    done
    [ -n "$changed" ] && log "置 governor disabled：$changed（单写者，避免与内核 thermal 交替写 cur_state）"
    return 0
}

gov_release() {
    [ "$GOV_HOLD" = "1" ] || return 0
    changed=''
    for z in $(gov_zones 2>/dev/null); do
        [ -w "$z/mode" ] || continue
        [ "$(cat "$z/mode" 2>/dev/null)" = "enabled" ] && continue
        printf 'enabled\n' > "$z/mode" 2>/dev/null && changed="$changed $(basename "$z")"
    done
    [ -n "$changed" ] && log "恢复 governor enabled：$changed（风扇交回内核 thermal）"
    return 0
}


# ---------------------------------------------------------------- 85℃ 热降频
# 2026-12-21：本机内核 CONFIG_CPU_THERMAL=y、dtb 的 cpu_passive(85℃) 也正确绑了
# cpu@0..3，但 cpufreq 冷却设备从未注册（/sys/class/thermal 只有 pwm-fan 一个），
# 85℃ passive map 无设备可绑、因此永远不会降频。这里用 scaling_max_freq 在用户态
# 补上：分级限频 + 3℃ 回差，只在变化时写一次并记日志。
CAP_ENABLE="${CAP_ENABLE:-1}"
CAP_T1="${CAP_T1:-85000}"; CAP_F1="${CAP_F1:-1416000}"
CAP_T2="${CAP_T2:-88000}"; CAP_F2="${CAP_F2:-1104000}"
CAP_T3="${CAP_T3:-90000}"; CAP_F3="${CAP_F3:-816000}"
CAP_T4="${CAP_T4:-92000}"; CAP_F4="${CAP_F4:-408000}"
CAP_BACK="${CAP_BACK:-82000}"
CAP_STATE="${CAP_STATE:-/run/s2-fan-hdd.capfreq}"
ALIVE="${ALIVE:-/run/s2-fan-hdd.alive}"
CPUFREQ_POLICY="${CPUFREQ_POLICY:-/sys/devices/system/cpu/cpufreq/policy0}"

cap_apply() {
    [ "$CAP_ENABLE" = "1" ] || return 0
    [ -w "$CPUFREQ_POLICY/scaling_max_freq" ] || return 0
    t=$(read_soc)
    case "$t" in ''|*[!0-9]*) return 0 ;; esac
    pmax=$(cat "$CPUFREQ_POLICY/cpuinfo_max_freq" 2>/dev/null)
    case "$pmax" in ''|*[!0-9]*) return 0 ;; esac
    cur=$(cat "$CPUFREQ_POLICY/scaling_max_freq" 2>/dev/null || echo "$pmax")
    last=$(cat "$CAP_STATE" 2>/dev/null || echo "$pmax")
    case "$last" in ''|*[!0-9]*) last=$pmax ;; esac

    if   [ "$t" -ge "$CAP_T4" ]; then want=$CAP_F4
    elif [ "$t" -ge "$CAP_T3" ]; then want=$CAP_F3
    elif [ "$t" -ge "$CAP_T2" ]; then want=$CAP_F2
    elif [ "$t" -ge "$CAP_T1" ]; then want=$CAP_F1
    elif [ "$t" -le "$CAP_BACK" ]; then want=$pmax
    elif [ "$last" = "$pmax" ]; then want=$pmax
    else want=$last; fi

    [ "$want" -lt "$CAP_F4" ] && want=$CAP_F4
    [ "$want" -gt "$pmax" ] && want=$pmax

    [ "$want" = "$cur" ] && [ "$want" = "$last" ] && return 0
    if printf '%s\n' "$want" > "$CPUFREQ_POLICY/scaling_max_freq" 2>/dev/null; then
        printf '%s\n' "$want" > "$CAP_STATE" 2>/dev/null || true
        if [ "$want" = "$pmax" ]; then
            log "SoC ${t} → 解除热降频，max_freq 恢复 ${want}"
        else
            log "SoC ${t} → 热降频，max_freq ${cur} → ${want}"
        fi
    fi
    return 0
}

main() {
    : > "$ALIVE" 2>/dev/null || true
    cap_apply
    # 让位检查必须放在最前：宁可这拍不写，也不能和 s2hw-daemon 抢 pwm1
    if hwctl_owns; then
        set_owner hwctl
        exit 0
    fi
    set_owner self

    CD=$(find_fan) || { log "未发现风扇 cooling device，本次跳过"; exit 0; }
    MAX=$(cat "$CD/max_state" 2>/dev/null || echo 0)
    case "$MAX" in ''|*[!0-9]*) log "max_state 不可读：$CD"; exit 1 ;; esac
    [ "$MAX" -gt 0 ] || { log "max_state=0，风扇不可控"; exit 1; }
    gov_hold

    SOC=$(read_soc)
    read_hdd; HDD="$HDD_T"
    HDD_NOTE=''
    case "$HDD_REASON" in
        sleep) HDD_NOTE=' 内置盘全待机' ;;
        none)  HDD_NOTE=' 传感器无读数' ;;
    esac

    LAST_L=0; LAST_T=0; LAST_S=0
    if [ -f "$STATE" ]; then
        read -r LAST_L LAST_T LAST_S < "$STATE" 2>/dev/null || true
        case "${LAST_L:-}" in ''|*[!0-9]*) LAST_L=0 ;; esac
        case "${LAST_T:-}" in ''|*[!0-9]*) LAST_T=0 ;; esac
        case "${LAST_S:-}" in ''|*[!0-9]*) LAST_S=0 ;; esac
        # 1.2.2：state 与当前曲线不自洽 → 丢弃沿用，按新曲线重算（改 conf 立即生效）
        if [ "$LAST_L" -gt 0 ] && ! carry_ok "$LAST_L" "$LAST_T"; then
            log "曲线已变（state ${LAST_L}/${LAST_T} 不在当前 HDD_CURVE），丢弃回差沿用"
            LAST_L=0; LAST_T=0
        fi
    fi

    # SoC 档位：阶梯查表 + 回差。降档要低于“上一档阈值 - SOC_HYST”，
    # 否则 62 ℃ 这种贴着常态温度（50~60 ℃）的锚点会被 ±1 ℃ 抖动打成 0↔1 反复启停。
    WANT=0
    if [ -n "$SOC" ]; then
        WANT=$(level_of "$SOC" "$SOC_CURVE")
        if [ "$SOC_HYST" -gt 0 ] && [ "$WANT" -lt "$LAST_S" ]; then
            TH=$(trip_of "$LAST_S" "$SOC_CURVE" || echo 0)
            if [ "$TH" -gt 0 ] && [ "$SOC" -gt $((TH - SOC_HYST)) ]; then
                WANT=$LAST_S
            fi
        fi
    else
        WANT=$LAST_S
    fi
    WANT_S=$WANT
    NEW_HDD_L=0; NEW_HDD_T=0
    if [ -n "$HDD" ]; then
        NEW_HDD_L=$(level_of "$HDD" "$HDD_CURVE")
        NEW_HDD_T=$(trip_of "$NEW_HDD_L" "$HDD_CURVE" || echo 0)
        # 回差：降档必须低于原档阈值 - HDD_HYST，避免在阈值上打摆
        if [ "$NEW_HDD_L" -lt "$LAST_L" ] && [ "$LAST_T" -gt 0 ] \
           && [ "$HDD" -gt $((LAST_T - HDD_HYST)) ]; then
            NEW_HDD_L=$LAST_L; NEW_HDD_T=$LAST_T
        fi
        [ "$NEW_HDD_L" -gt "$WANT" ] && WANT=$NEW_HDD_L
        [ "$WANT" -gt "$MAX" ] && WANT=$MAX
    elif [ "$HDD_REASON" = "sleep" ]; then
        # 内置盘全在待机/休眠：盘是凉的，HDD 档归零，别让风扇空转
        NEW_HDD_L=0; NEW_HDD_T=0
    else
        # 盘醒着但读不到传感器（无 drivetemp）：沿用上次 HDD 档位，不误判成 0℃
        NEW_HDD_L=$LAST_L; NEW_HDD_T=$LAST_T
        [ "$NEW_HDD_L" -gt "$WANT" ] && WANT=$NEW_HDD_L
    fi

    CUR=$(cat "$CD/cur_state" 2>/dev/null || echo -1)
    if [ "$CUR" != "$WANT" ]; then
        if printf '%s\n' "$WANT" > "$CD/cur_state" 2>/dev/null; then
            log "cur_state $CUR → $WANT（SoC ${SOC:-NA} / HDD ${HDD:-NA}${HDD_NOTE}）"
        else
            log "写 $CD/cur_state 失败"
            exit 1
        fi
    fi
    printf '%s %s %s\n' "$NEW_HDD_L" "$NEW_HDD_T" "$WANT_S" > "$STATE" 2>/dev/null || true
    exit 0
}

main
