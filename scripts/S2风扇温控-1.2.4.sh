#!/usr/bin/env bash
# =====================================================================
# S2风扇温控-1.2.4.sh —— HDD + SoC 简化温控（与硬件管家共存）
#
# 1.2.3 变更（一条）：SoC 侧补回差。此前只有 HDD 有 HDD_HYST，SoC 是纯阶梯查表，
#   62 ℃ 这个锚点贴着常态温度（50~60 ℃），±1 ℃ 抖动会把风扇打成 0↔1 反复启停；
#   现在 SoC 降档也要低于「原档阈值 − SOC_HYST」。state 由两列扩成三列
#   （HDD 档 / HDD 阈值 / SoC 档），旧两列文件照样能读；SOC_HYST=0 退化为纯阶梯。
#   回差口径与 DTB trips 的 hysteresis 统一为 2000（毫摄氏度）。
#
# 1.2.4 变更（一条，但补的是硬缺口）：85 ℃ 热降频。
#   本机内核 CONFIG_CPU_THERMAL=y 而 CONFIG_CPU_FREQ_THERMAL 未开，cpufreq cooling
#   device 从不注册（/sys/class/thermal 只有 pwm-fan），dtb 里 85 ℃ passive map 没有
#   设备可绑 —— 实测满载直奔 90 ℃ 也不降频，只能靠 95 ℃ critical 硬保护。
#   现在引擎新增 cap_apply()：按 SoC 温度分级写 policy0/scaling_max_freq
#   （85→1416000 / 88→1104000 / 90→816000 / 92→408000，≤82 ℃ 才回满频，只在变化时写一次）。
#   配套产出 fail-safe 三件（s2-thermal-cap-guard.sh/.service/.timer）：引擎心跳
#   陈旧 >90 s 且 max_freq 仍被压低时把上限还回去，避免计时器停摆后限频永久残留。
#   conf 增 CAP_* 段（取值与引擎内建默认一致）。
#
# 1.2.2 变更（一条）：state 里的 (档,阈值) 若不在当前 HDD_CURVE 里（用户改过 conf），
#   丢弃回差沿用，立即按新曲线重算。1.2.1 及以前，改 conf 后老阈值仍参与回差判定，
#   盘温卡在 老阈值-HYST 之上时风扇会一直停在旧档，新曲线等于不生效。
#
# 1.2.1 变更（只有一个，但很关键）：
#   与 governor 的互斥。1.2.0 靠"内核偶发写入会在下一拍被统一"来抢控制权，
#   这在 MODE=native（管家把 governor 恢复成 enabled）时会变成两个写者交替
#   写同一个 cur_state：内核秒级写、本引擎 5 s 写，档位来回抖、HDD 温度实际
#   不生效。1.2.1 改为：本引擎接管时，把「冷却链路里绑了本风扇的」thermal_zone
#   的 mode 置 disabled（只碰 mode，不动 trip 点，95℃ crit 保护原样在）；
#   让位给管家时不碰；卸载/停用（--uninstall）时恢复 enabled 还给内核。
#   于是「管家选系统默认」= 交回内嵌引擎（SoC+HDD 都算），不再半途失效。
#
# 为什么是用户态：
#   dtb 的 thermal-zones 只有 cpu-thermal / gpu-thermal（tsadc），HDD 温度是
#   运行期 hwmon 才出现的，内核不会把它当 thermal sensor 接进 cooling-maps。
#   所以本模块读「SoC 温度 + HDD 温度」，直接写内核已注册的 pwm-fan
#   cooling device 的 cur_state（0..max_state），不碰 dtb、不动内核驱动。
#
# 采温纪律（1.2.0 新增，实测口径来自 sda/sdb/sdc 三盘对照）：
#   ① 只认机械盘：/sys/block/sdX/queue/rotational=1。SSD / eMMC / NVMe 一律不计
#      （它们常年 40℃+ 且与机箱风道无关，混进来只会把曲线长期顶在中高档）。
#   ② 只认内置 SATA：realpath 里必须出现 /ata，出现 /usb 的一律排除——
#      实测本机 sdc 就是挂 fcc00000.usb 下的扩展盘，rot=1 也是机械盘，
#      不排除就会被当成内置盘参与取最大值。
#   ③ 防破坏休眠：待机/休眠盘不探测。只允许两件事：
#        · hdparm -C 查 ATA 电源态（CHECK POWER MODE，不读扇区、不重置 spindown 计时）
#        · 读 drivetemp hwmon 的 temp1_input（内核缓存的最近一次温度，不唤醒）
#      smartctl 只在「没有 hwmon 且有盘醒着」时才用，且强制 -n standby（盘睡了直接退出码 2）。
#      所以刷完机不会因为温控把盘叫醒，休眠策略仍然是系统的。
#   ④ 全部内置盘都睡 → HDD 档归零（盘都凉着，不需要风）；
#      只有「传感器读不到但盘醒着」才沿用上次档位，避免误判成 0℃。
#
# 与内核的关系（关键）：
#   内核原来的 active trip 仍在，95℃ crit 保护一点没动。本模块的 SoC 曲线
#   取 62→1 / 70→2 / 75→4 / 80→5（与 DTB trips 同一组锚点），接管只可能更凉、不会更热。
#   1.2.1 起接管时显式置 governor disabled（GOV_HOLD=1），单写者、不抖。
#
# 与硬件管家（s2hwctl）的兼容（1.1.0 新增，写在前面）：
#   管家的风扇策略锚点是 /etc/s2hwctl/fan.conf，键 MODE：
#     MODE=native  → 管家「交回系统」，一个字节都不写（新装默认就是它）
#     MODE=auto    → 管家自己的 s2hw-daemon 按 4 s 节奏写 pwm1 占空比
#   两个写者同时写会互相覆盖，所以本引擎每拍先看这条：
#     · 管家在且 MODE≠native → 本引擎让位，不写 cur_state（记一行日志，状态变化才记）
#     · 管家不在 / 已卸载 / MODE=native → 本引擎接管
#   于是：不装管家=自带 HDD 温控；装了管家没动设置=仍由本引擎控；
#   在管家界面里选了任何档=管家接管并可自定义；把它切回「交回系统」= 立刻还给本引擎。
#   拔插式切换，两边都不需要重启，也不存在双写。
#   注意：管家卡片上「系统默认 = 只有 CPU 温控、硬盘不参与」是它没有本引擎时的
#   文案。本引擎在 MODE=native 下接管并 hold 住 governor，实际是 SoC+HDD 两路。
#
# 用法：
#   sudo bash S2风扇温控-1.2.4.sh --check         # 只读体检：设备/曲线/温度/谁在控
#   sudo bash S2风扇温控-1.2.4.sh --install       # 装到本机（/ + systemd）
#   sudo bash S2风扇温控-1.2.4.sh --stage <root>  # 只落盘到给定 root（镜像打包用）
#   sudo bash S2风扇温控-1.2.4.sh --uninstall     # 卸载（并把 governor 还给内核）
#
# 退出码：0 成功 / 1 参数或环境 / 2 校验失败 / 3 写入失败
# =====================================================================
set -uo pipefail

VER='1.2.4'
TITLE='S2 风扇温控'
MODE=''
STAGE_ROOT=''
DID=0
BAD=0

say()  { printf '%s\n' "$*"; }
ok()   { printf '  ✔ %s\n' "$*"; }
warn() { printf '  ⚠ %s\n' "$*" >&2; }
err()  { printf '  ✘ %s\n' "$*" >&2; }
die()  { local rc="$1"; shift; printf '\n❌ %s\n\n' "$*" >&2; exit "$rc"; }

while [ $# -gt 0 ]; do
    case "$1" in
        --check)     MODE=check; shift ;;
        --install)   MODE=install; shift ;;
        --stage)     [ $# -ge 2 ] || die 1 "--stage 需要目标 root"; MODE=stage; STAGE_ROOT="$2"; shift 2 ;;
        --uninstall) MODE=uninstall; shift ;;
        -h|--help)   sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -v|--version) printf '%s %s\n' "$TITLE" "$VER"; exit 0 ;;
        *)           die 1 "未知参数：$1" ;;
    esac
done
[ -n "$MODE" ] || MODE=check

# ------------------------------------------------------------------ 引擎正文
engine_text() {
cat <<'ENGINE'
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
ENGINE
}

conf_text() {
cat <<'CONF'
# S2 风扇温控配置（s2-fan-hdd.sh 读取，改完下一次采样即生效，无需重启）
#
# 曲线格式：温度(毫摄氏度):cooling_device 档位，可写多段，取满足条件的最高档
# SoC 曲线默认对齐 dtb 基线 62/70/75/80，档位取 1/2/4/5（与 dtb 同一组锚点）
SOC_CURVE='62000:1 70000:2 75000:4 80000:5'
# HDD 曲线：45℃ 起补风，50℃ 加档，55℃ 拉满
HDD_CURVE='45000:2 50000:3 55000:5'
# 降档回差（毫摄氏度）：SoC 与 HDD 各一套，与 dtb trips 的 hysteresis 同口径（2000）
SOC_HYST='2000'
HDD_HYST='2000'
# 85 ℃ 热降频（内核 cpufreq cooling 缺失，引擎用 scaling_max_freq 在用户态补）
# 分级：85→1416000 / 88→1104000 / 90→816000 / 92→408000；降到 82 ℃ 及以下才回满频
CAP_ENABLE='1'
CAP_T1='85000'
CAP_F1='1416000'
CAP_T2='88000'
CAP_F2='1104000'
CAP_T3='90000'
CAP_F3='816000'
CAP_T4='92000'
CAP_F4='408000'
CAP_BACK='82000'
# 采温纪律（三项都建议保持 1，实测口径见文件头）
HDD_ONLY_ROTATIONAL='1'   # 只计机械盘（rotational=1），排除 SSD / eMMC / NVMe
HDD_ONLY_SATA='1'         # 只计内置 SATA 链路（路径含 /ata），排除 USB 扩展盘
HDD_NO_WAKE='1'           # 待机/休眠盘不探测，只用 hdparm -C 查询电源态
# 接管时把绑了本风扇的 thermal_zone 置 mode=disabled（单写者）。0 = 不碰 governor，
# 那种情况下 MODE=native 会与内核 thermal 交替写 cur_state（1.2.0 的老行为，不推荐）。
GOV_HOLD='1'
HDD_SMART_FALLBACK='1'    # 无 hwmon 且盘醒着时才用 smartctl，且强制 -n standby
# 硬件管家（s2hwctl）兼容：管家 MODE≠native 且在跑时让位，免得两边抢 pwm1
HWCTL_CONF='/etc/s2hwctl/fan.conf'
HWCTL_STATUS='/var/lib/s2hwctl/fan-status'
DEFER_TO_HWCTL='1'
# 运行期状态与日志
STATE='/run/s2-fan-hdd.state'
OWNER='/run/s2-fan-hdd.owner'
LOG='/var/log/s2-fan-hdd.log'
CONF
}

svc_text() {
cat <<'SVC'
[Unit]
Description=S2 fan control (HDD + SoC), one shot per timer tick
After=local-fs.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/s2-fan-hdd.sh
TimeoutStartSec=20
Nice=5
SVC
}

timer_text() {
cat <<'TMR'
[Unit]
Description=S2 fan control sampler (5 s)

[Timer]
OnBootSec=90
OnUnitActiveSec=5
AccuracySec=1s
Unit=s2-fan-hdd.service

[Install]
WantedBy=timers.target
TMR
}

guard_sh_text() {
cat <<'GDSH'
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
GDSH
}

guard_svc_text() {
cat <<'GDSVC'
[Unit]
Description=S2 thermal cap fail-safe (restore cpufreq max when engine heartbeat stale)
After=local-fs.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/s2-thermal-cap-guard.sh
GDSVC
}

guard_tmr_text() {
cat <<'GDTMR'
[Unit]
Description=S2 thermal cap fail-safe timer (30 s)

[Timer]
OnBootSec=60
OnUnitActiveSec=30
Unit=s2-thermal-cap-guard.service

[Install]
WantedBy=timers.target
GDTMR
}

# ------------------------------------------------------------------ 落盘
write_all() {
    local root="$1"
    BAD=0
    mkdir -p "$root/usr/local/sbin" "$root/etc/systemd/system" "$root/etc" || die 3 "建目录失败：$root"
    engine_text > "$root/usr/local/sbin/s2-fan-hdd.sh" || die 3 "写 s2-fan-hdd.sh 失败"
    chmod 755 "$root/usr/local/sbin/s2-fan-hdd.sh" || die 3 "改权限失败"
    ok "$root/usr/local/sbin/s2-fan-hdd.sh  $(stat -c '%a %s' "$root/usr/local/sbin/s2-fan-hdd.sh")"
    conf_text > "$root/etc/s2-fan-hdd.conf" || die 3 "写 conf 失败"
    chmod 644 "$root/etc/s2-fan-hdd.conf"
    ok "$root/etc/s2-fan-hdd.conf"
    svc_text > "$root/etc/systemd/system/s2-fan-hdd.service" || die 3 "写 service 失败"
    chmod 644 "$root/etc/systemd/system/s2-fan-hdd.service"
    ok "$root/etc/systemd/system/s2-fan-hdd.service"
    timer_text > "$root/etc/systemd/system/s2-fan-hdd.timer" || die 3 "写 timer 失败"
    chmod 644 "$root/etc/systemd/system/s2-fan-hdd.timer"
    ok "$root/etc/systemd/system/s2-fan-hdd.timer"
    mkdir -p "$root/etc/systemd/system/timers.target.wants"
    ln -sfn /etc/systemd/system/s2-fan-hdd.timer "$root/etc/systemd/system/timers.target.wants/s2-fan-hdd.timer" \
        || die 3 "建 timer 自启链失败"
    ok "$root/etc/systemd/system/timers.target.wants/s2-fan-hdd.timer"
    guard_sh_text > "$root/usr/local/sbin/s2-thermal-cap-guard.sh" || die 3 "写热降频兜底脚本失败"
    chmod 755 "$root/usr/local/sbin/s2-thermal-cap-guard.sh"
    ok "$root/usr/local/sbin/s2-thermal-cap-guard.sh  $(stat -c '%a %s' "$root/usr/local/sbin/s2-thermal-cap-guard.sh")"
    guard_svc_text > "$root/etc/systemd/system/s2-thermal-cap-guard.service" || die 3 "写热降频兜底 service 失败"
    chmod 644 "$root/etc/systemd/system/s2-thermal-cap-guard.service"
    ok "$root/etc/systemd/system/s2-thermal-cap-guard.service"
    guard_tmr_text > "$root/etc/systemd/system/s2-thermal-cap-guard.timer" || die 3 "写热降频兜底 timer 失败"
    chmod 644 "$root/etc/systemd/system/s2-thermal-cap-guard.timer"
    ok "$root/etc/systemd/system/s2-thermal-cap-guard.timer"
    ln -sfn /etc/systemd/system/s2-thermal-cap-guard.timer "$root/etc/systemd/system/timers.target.wants/s2-thermal-cap-guard.timer" \
        || die 3 "建热降频兜底 timer 自启链失败"
    ok "$root/etc/systemd/system/timers.target.wants/s2-thermal-cap-guard.timer"
    # 引擎语法自检（只在本机有 sh 时做，沙盒里也做）
    if command -v sh >/dev/null 2>&1; then
        sh -n "$root/usr/local/sbin/s2-fan-hdd.sh" || die 2 "生成的引擎语法错误"
        sh -n "$root/usr/local/sbin/s2-thermal-cap-guard.sh" || die 2 "生成的热降频兜底脚本语法错误"
    fi
}

# ------------------------------------------------------------------ 体检
do_check() {
    say "=== $TITLE $VER 体检（只读） ==="
    say ""
    say "--- cooling device ---"
    found=0
    for d in /sys/class/thermal/cooling_device*; do
        [ -r "$d/type" ] || continue
        t=$(cat "$d/type" 2>/dev/null)
        cur=$(cat "$d/cur_state" 2>/dev/null || echo -)
        mx=$(cat "$d/max_state" 2>/dev/null || echo -)
        case "$t" in *fan*|*Fan*|*pwm*) mark='  ← 本模块会接管' ; found=1 ;; *) mark='' ;; esac
        say "  $(basename "$d")  type=$t  cur=$cur/max=$mx$mark"
    done
    [ "$found" = 1 ] || warn "没有 type 含 fan/pwm 的 cooling device：风扇可能没绑到 thermal，或机型不同"

    say ""
    say "--- thermal zone ---"
    for z in /sys/class/thermal/thermal_zone*; do
        [ -r "$z/temp" ] || continue
        t=$(cat "$z/temp" 2>/dev/null)
        ty=$(cat "$z/type" 2>/dev/null)
        trips=''
        for p in "$z"/trip_point_*_temp; do
            [ -r "$p" ] || continue
            i=$(basename "$p" | sed 's/trip_point_//; s/_temp//')
            tp=$(cat "$p" 2>/dev/null)
            tt=$(cat "$z/trip_point_${i}_type" 2>/dev/null)
            trips="$trips ${tp}(${tt})"
        done
        say "  $(basename "$z")  type=$ty  mode=$(cat "$z/mode" 2>/dev/null || echo -)  temp=${t}   trips:$trips"
    done

    say ""
    say "--- 硬盘（逐盘判定：只机械盘 + 只内置 SATA + 待机不探测）---"
    . /etc/s2-fan-hdd.conf 2>/dev/null || true
    ROT_ON="${HDD_ONLY_ROTATIONAL:-1}"; SATA_ON="${HDD_ONLY_SATA:-1}"
    NOWAKE="${HDD_NO_WAKE:-1}"; SMART_FB="${HDD_SMART_FALLBACK:-1}"
    n_all=0; n_use=0; hmax=''
    for d in /sys/block/sd*; do
        [ -e "$d" ] || continue
        dev=${d##*/}
        rot=$(cat "$d/queue/rotational" 2>/dev/null || echo NA)
        rp=$(readlink -f "$d" 2>/dev/null)
        link=其他; case "$rp" in *"/usb"*) link=USB扩展 ;; *"/ata"*) link=内置SATA ;; esac
        # hdparm -C 的输出版本不一：有的打 "drive state is: standby"，有的先打 "/dev/sdX:" 再打 " standby"
        pw_=$(command -v hdparm >/dev/null 2>&1 && hdparm -C "/dev/$dev" 2>/dev/null | tr 'A-Z' 'a-z' | sed 's/.*drive state is:[ ]*//' | tr -d ' \r' | grep -v '^$' | tail -n1) || pw_=unknown
        [ -n "$pw_" ] || pw_=unknown
        hw=''; for f in "$d/device/hwmon/hwmon"*/temp1_input; do [ -r "$f" ] && hw=$(cat "$f" 2>/dev/null) && break; done
        why=''; use=1
        [ "$ROT_ON" = 1 ] && [ "$rot" != 1 ] && { why="SSD/非机械"; use=0; }
        if [ "$SATA_ON" = 1 ] && [ "$use" = 1 ]; then
            case "$link" in 内置SATA) : ;; *) why="$link"; use=0 ;; esac
        fi
        if [ "$NOWAKE" = 1 ] && [ "$use" = 1 ]; then
            case "${pw_:-}" in *standby*|*sleeping*) why="待机不探测"; use=0 ;; esac
        fi
        if [ "$use" = 1 ]; then n_use=$((n_use+1)); fi
        say "  $dev  rot=$rot  $link  power=${pw_:-?}  temp=${hw:-NA}  → $([ "$use" = 1 ] && echo 计入 || echo "排除($why)")"
        if [ "$use" = 1 ] && [ -n "$hw" ]; then
            [ -z "$hmax" ] || [ "$hw" -gt "$hmax" ] && hmax=$hw
        fi
        n_all=$((n_all+1))
    done
    [ "$n_all" -gt 0 ] || say "  没有 sd* 块设备"
    say "  合计：候选 $n_all 块，计入 $n_use 块，取最大值 ${hmax:-NA}"
    if [ "$SMART_FB" = 1 ] && command -v smartctl >/dev/null 2>&1; then
        say "  （smartctl 仅在无 hwmon 且盘醒着时调用，且强制 -n standby，不会唤醒休眠盘）"
    fi

    say ""
    say "--- 硬件管家兼容 ---"
    HC='/etc/s2hwctl/fan.conf'
    if [ -f "$HC" ]; then
        hm=$(sed -n 's/^[[:space:]]*MODE[[:space:]]*=[[:space:]]*//p' "$HC" 2>/dev/null | head -n 1 | tr -d '\r')
        hp=$(sed -n 's/^[[:space:]]*POLICY[[:space:]]*=[[:space:]]*//p' "$HC" 2>/dev/null | head -n 1 | tr -d '\r')
        say "  fan.conf: MODE=${hm:-未写}  POLICY=${hp:-未写}"
        if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet s2hw-daemon 2>/dev/null; then
            say "  s2hw-daemon: 运行中"
            hup=1
        else
            say "  s2hw-daemon: 未运行"
            hup=0
        fi
        case "$(printf '%s' "${hm:-native}" | tr 'A-Z' 'a-z')" in
            native) say "  → 管家已交回系统：本模块接管（SoC+HDD 两路，62/70/75/80 + 45/50/55），并 hold governor disabled" ;;
            *) if [ "$hup" = 1 ]; then
                   say "  → 管家接管：本模块让位，自定义曲线在管家界面里调，改完 4 秒生效"
               else
                   say "  → 管家 MODE≠native 但守护没跑：本模块兜底接管（不让风扇失控）"
               fi ;;
        esac
    else
        say "  未安装硬件管家：本模块独占风扇（镜像内置的默认形态）"
    fi

    say ""
    say "--- 85℃ 热降频（用户态 cap） ---"
    CP0=/sys/devices/system/cpu/cpufreq/policy0
    if [ -r "$CP0/scaling_max_freq" ]; then
        cmax=$(cat "$CP0/scaling_max_freq" 2>/dev/null || echo -)
        ctop=$(cat "$CP0/cpuinfo_max_freq" 2>/dev/null || echo -)
        say "  scaling_max_freq=${cmax} / cpuinfo_max_freq=${ctop}"
        if [ "$cmax" = "$ctop" ]; then say "  当前未被限频"; else say "  当前被限频（引擎 cap_apply 在管）"; fi
        [ -f /run/s2-fan-hdd.capfreq ] && say "  上次写入值：$(cat /run/s2-fan-hdd.capfreq 2>/dev/null)"
        if [ -f /run/s2-fan-hdd.alive ]; then
            age=$(( $(date +%s) - $(stat -c %Y /run/s2-fan-hdd.alive 2>/dev/null || echo 0) ))
            say "  引擎心跳：${age}s 前（>90s 视为陈旧，兜底脚本会还频）"
        else
            say "  引擎心跳：/run/s2-fan-hdd.alive 不存在（引擎未跑过）"
        fi
    else
        say "  无 $CP0/scaling_max_freq：本机没有 cpufreq，热降频不可用"
    fi
    if command -v systemctl >/dev/null 2>&1; then
        systemctl is-active --quiet s2-thermal-cap-guard.timer \
            && say "  s2-thermal-cap-guard.timer: active" \
            || say "  s2-thermal-cap-guard.timer: 未运行（限频残留时没人兜底）"
    fi

    say ""
    say "--- 若按当前配置计算 ---"
    if [ -f /etc/s2-fan-hdd.conf ]; then . /etc/s2-fan-hdd.conf 2>/dev/null || true; fi
    SOC_CURVE="${SOC_CURVE:-62000:1 70000:2 75000:4 80000:5}"
    HDD_CURVE="${HDD_CURVE:-45000:2 50000:3 55000:5}"
    soc=''
    for z in /sys/class/thermal/thermal_zone*; do
        [ -r "$z/temp" ] || continue
        ty=$(cat "$z/type" 2>/dev/null)
        case "$ty" in *cpu*|*soc*|*tsadc*|*SoC*) ;; *) continue ;; esac
        v=$(cat "$z/temp" 2>/dev/null); case "$v" in ''|*[!0-9-]*) continue ;; esac
        [ -z "$soc" ] || [ "$v" -gt "$soc" ] && soc=$v
    done
    hdd="${hmax:-}"
    lv() { t="$1"; c="$2"; l=0; for p in $c; do th=${p%%:*}; st=${p##*:}; [ "$t" -ge "$th" ] && [ "$st" -gt "$l" ] && l=$st; done; echo "$l"; }
    ws=0; [ -n "$soc" ] && ws=$(lv "$soc" "$SOC_CURVE")
    wh=0; [ -n "$hdd" ] && wh=$(lv "$hdd" "$HDD_CURVE")
    w=$ws; [ "$wh" -gt "$w" ] && w=$wh
    say "  SoC=${soc:-NA} → 档 $ws ；HDD=${hdd:-NA} → 档 $wh ；合成目标档 $w"
    if [ -z "$hdd" ] && [ "$n_use" = 0 ] && [ "$n_all" -gt 0 ]; then
        say "  （内置盘当前全是待机：引擎会让 HDD 档归零，只按 SoC 走）"
    fi
    say ""
    ok "体检完成（未做任何写入）"
}

# ------------------------------------------------------------------ 安装 / 卸载
do_install() {
    [ "$(id -u)" -eq 0 ] || die 1 "需要 root：sudo bash $0 --install"
    say "=== 安装 $TITLE $VER ==="
    write_all ""
    if command -v systemctl >/dev/null 2>&1; then
        systemctl daemon-reload && ok "daemon-reload"
        systemctl enable --now s2-fan-hdd.timer >/dev/null 2>&1 && ok "已启用 s2-fan-hdd.timer" \
            || warn "enable --now 失败，手动：systemctl enable --now s2-fan-hdd.timer"
        systemctl enable --now s2-thermal-cap-guard.timer >/dev/null 2>&1 && ok "已启用 s2-thermal-cap-guard.timer" \
            || warn "enable --now 失败，手动：systemctl enable --now s2-thermal-cap-guard.timer"
        systemctl start s2-fan-hdd.service >/dev/null 2>&1 || true
    else
        warn "当前环境没有 systemctl，落盘完成但未启用"
    fi
    say ""
    say "  验收："
    say "    systemctl list-timers | grep s2-fan"
    say "    cat /sys/devices/system/cpu/cpufreq/policy0/scaling_max_freq"
    say "    bash $0 --check"
    say "    tail -f /var/log/s2-fan-hdd.log"
    exit 0
}

do_stage() {
    local root="$1"
    [ -d "$root" ] || die 1 "目标 root 不存在：$root"
    say "=== 落盘到 $root（不启用、不动本机 systemd） ==="
    write_all "$root"
    exit 0
}

do_uninstall() {
    [ "$(id -u)" -eq 0 ] || die 1 "需要 root：sudo bash $0 --uninstall"
    say "=== 卸载 $TITLE ==="
    if command -v systemctl >/dev/null 2>&1; then
        systemctl disable --now s2-fan-hdd.timer >/dev/null 2>&1 && ok "已停用 timer"
        systemctl disable --now s2-thermal-cap-guard.timer >/dev/null 2>&1 && ok "已停用热降频兜底 timer"
    fi
    # governor 还给内核（本模块接管期间把它置过 disabled）
    for d in /sys/class/thermal/cooling_device*; do
        case "$(cat "$d/type" 2>/dev/null)" in *fan*|*Fan*|*pwm*|'') ;; *) continue ;; esac
        want=$(basename "$d")
        for z in /sys/class/thermal/thermal_zone*; do
            for l in "$z"/cdev*; do
                if [ -e "$l" ] && [ "$(basename "$(readlink -f "$l" 2>/dev/null)")" = "$want" ] \
                   && [ "$(cat "$z/mode" 2>/dev/null)" = "disabled" ] && [ -w "$z/mode" ]; then
                    printf 'enabled\n' > "$z/mode" 2>/dev/null && ok "governor $(basename "$z") → enabled"
                fi
            done
        done
    done
    # 热降频：卸载等于撤掉限频，必须把 max_freq 还回满频，不能把限频留给机器
    P0=/sys/devices/system/cpu/cpufreq/policy0
    if [ -w "$P0/scaling_max_freq" ]; then
        ptop=$(cat "$P0/cpuinfo_max_freq" 2>/dev/null || echo '')
        case "$ptop" in
            ''|*[!0-9]*) : ;;
            *) printf '%s\n' "$ptop" > "$P0/scaling_max_freq" 2>/dev/null && ok "max_freq 已恢复 $ptop" ;;
        esac
    fi
    rm -f /etc/systemd/system/s2-fan-hdd.timer /etc/systemd/system/s2-fan-hdd.service \
          /etc/systemd/system/timers.target.wants/s2-fan-hdd.timer \
          /etc/systemd/system/s2-thermal-cap-guard.timer /etc/systemd/system/s2-thermal-cap-guard.service \
          /etc/systemd/system/timers.target.wants/s2-thermal-cap-guard.timer \
          /usr/local/sbin/s2-fan-hdd.sh /usr/local/sbin/s2-thermal-cap-guard.sh /etc/s2-fan-hdd.conf \
          /run/s2-fan-hdd.state /run/s2-fan-hdd.owner /run/s2-fan-hdd.capfreq /run/s2-fan-hdd.alive
    ok "已删除单元、引擎与配置（日志保留：/var/log/s2-fan-hdd.log）"
    say "  风扇控制权交回内核 active trip（重启后按 dtb 基线走）；"
    say "  若装了硬件管家，它自己的策略不受影响，动一下界面即重新接管。"
    exit 0
}

case "$MODE" in
    check)     do_check ;;
    install)   do_install ;;
    stage)     do_stage "$STAGE_ROOT" ;;
    uninstall) do_uninstall ;;
esac
