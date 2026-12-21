#!/usr/bin/env bash
# =====================================================================
# S2镜像制作-1.2.5.sh
#   把「base 参考库运行态 1.0.10」（含 HDD+SoC 风扇温控）+「自愈 2.0.2（--model 1|2|3 选档）」
#   离线嵌进 fnOS 底图，产出一张刷完机即自带 r2 dtb + 所选自愈档位的镜像。
#
# 为什么嵌运行态而不是只嵌文件：
#   自愈引擎 s2-heal.sh 用 `ls /var/lib/s2-ref | grep '^s2-base-pkg-.*\.run$'
#   | sort -V | tail -1` 找库内安装器，并只认 /var/lib/s2-ref/active/manifest.json。
#   只落 dtb/fnEnv 而不落库，开机自愈会报「库内没有 base 安装器」并空转。
#   库在 → 将来把 s2-base-pkg-1.0.10.run / S2自愈-2.x.run 丢进设备装即可换代，
#   引擎一行不改，镜像不用重出。
#
# 嵌什么（只动镜像的 root(btrfs) 与 boot(ext4) 两个分区）：
#   /var/lib/s2-ref/<ZIPNAME>          444  参考库唯一真源
#   /var/lib/s2-ref/<RUNNAME>          644  库内安装器（自愈回写时调它 --apply）
#   /var/lib/s2-ref/active/**               解包态（manifest.json + files/）
#   base manifest.json 的全部 copy / setkey / enable 行
#     例：/boot/dtb/rockchip/rk3568-wocyber-s2-r2.dtb
#         /boot/board.json 、/boot/fnEnv.txt 的 fdtfile
#         /etc/modules-load.d/s2-rtc-first.conf
#         /etc/systemd/system/scsi-rescan.service + multi-user.target.wants 软链
#   自愈（按 --model 选的档位，tier<=a/b/c）：
#         /usr/local/sbin/s2-heal.sh (755)
#         /etc/systemd/system/s2-heal-base.service（.b 版）
#         multi-user.target.wants/ 与 shutdown.target.wants/ 两条软链
#   第 3 档（C 模式）才落 watch.path/service 与 audit.timer/service；1/2 档不装。
#
# 风扇温控：由 base 1.0.10 自带（1.0.5 引入，1.0.6 加 governor 互斥，1.0.10 补 85℃ 热降频），
#   不是独立开关。base 1.0.10 的 manifest 含 10 条 copy + 1 条 setkey + 3 条 enable：
#     /usr/local/sbin/s2-fan-hdd.sh (755)   引擎：读 SoC+HDD，写 pwm-fan cur_state；
#                                           并按 SoC 温度分级写 scaling_max_freq（85/88/90/92 ℃）
#     /etc/systemd/system/s2-fan-hdd.service
#     /etc/systemd/system/s2-fan-hdd.timer  OnBootSec=90 / OnUnitActiveSec=5
#     /usr/local/sbin/s2-thermal-cap-guard.sh (755)   热降频 fail-safe（心跳陈旧即还频）
#     /etc/systemd/system/s2-thermal-cap-guard.service
#     /etc/systemd/system/s2-thermal-cap-guard.timer  OnBootSec=60 / OnUnitActiveSec=30
#     enable → timers.target.wants/{s2-fan-hdd,s2-thermal-cap-guard}.timer
#   曲线 conf 不进包：引擎内建默认（SoC 62/70/75/80 → 1/2/4/5；HDD 45/50/55 → 2/3/5；CAP_* 内置），
#   不嵌 /etc/s2-fan-hdd.conf：引擎只 source、不会自动生成，要改曲线得手建；
#   好处：OTA 覆盖系统区后，自愈重放 base manifest 即把温控挂回来，无需第二套逻辑。
#
# 可选：--fan <S2风扇温控-x.sh>（仅用于试用比 base 内更新的风扇包）
#   调用该包自己的 --stage 落盘，落点与 base 内建完全一致，后写覆盖先写。
#   不带 --fan 时，温控来自 base 1.0.10。
#
#   LED / beep 声光美化：不嵌。fnOS 默认灯态（power 绿灯常亮 + SATA 随 ata 触发器闪 +
#     beep 静音）本身就是合法状态；声光实现在 2.0.3 起已并入硬件管家（s2-led-glow.sh /
#     glow-installed），同装会抢同一对电源灯与蜂鸣器，需要声光就装管家，镜像不预置。
# 1.1.1：仅改动本注释块——写明「LED/beep 一律不嵌」并明确配套风扇包为 1.2.0，逻辑零变化。
# 1.2.1：配 base 1.0.6（风扇引擎 1.2.1）。风扇落点改为无条件复核（不再挂 --fan），
#   复核里加一条反向断言：镜像里出现 /etc/s2-fan-hdd.conf 就判失败（conf 不进包）。
# 1.2.5：配 base 1.0.10（base 侧补 85℃ 用户态热降频 + fail-safe 三件）。本脚本逻辑零变化，
#   仅版本闸跟到 1.0.10；落点仍按包内 manifest 走，温控从 4 个落点变成 6 个 + 两个 timer 自启。
# 1.2.4：自愈档位改成 --model 1|2|3（与自愈包菜单同一套编号，对应 tier a/b/c），
#   不再靠改脚本里的 HEAL_TIER；
#   自愈包改为可选 --heal（不给就自动找 S2自愈-<期望版本>.run），位置参数回到两个。
#   1.2.3：配 base 1.0.8（base 侧修 /boot 被误挂只读）；本脚本逻辑零变化，仅版本闸跟到 1.0.8。
# 1.2.2：配 base 1.0.7（风扇引擎 1.2.2）。引擎侧修的是「state 与当前曲线不自洽就丢弃
#   回差沿用」，用户改 /etc/s2-fan-hdd.conf 立即生效，不必再手工删 /run/s2-fan-hdd.state。
#   本脚本逻辑零变化，仅版本闸跟到 1.0.7。

# 不嵌什么：
#   硬件管家（/vol1/@appcenter/s2hwctl 属应用数据，镜像里没有该应用；
#   风扇温控不依赖它，dtb-r2 的 thermal + pwm-fan 加本模块即可）
#
# 用法（Linux 主机，需要 root）：
#   sudo bash S2镜像制作-1.2.5.sh <底图.img> <s2-base-pkg-x.run> \
#        --model <1|2|3> -o <输出.img> [--heal <S2自愈-x.run>] [--fan <风扇温控包.sh>] \
#        [--plan] [--keep] [--allow-ver]
#
#   --model <1|2|3>  自愈档位，与原包菜单同一套编号，默认 2：
#       1 = A 模式   开机一次
#       2 = B 模式   A + 关机前
#       3 = C 模式   A + B + 运行期实时监视 + 每日巡检
#     编号直接对应 S2自愈-*.run 菜单里的 1/2/3 与包内 tier a/b/c；
#     档位只决定落哪些单元文件，落点与判据完全一致，换档只换镜像、不改包。
#   --heal <包>   自愈包路径；不给就在 <base 包同目录> / 其下 pkg / ./pkg 里找 S2自愈-*.run，取版本最高者
#   --fan <包>    用更新的风扇包覆盖 base 内建三件（调用该包的 --stage 落盘，试用新版本时才要）
#   --plan        只验包 + 打印落点计划，不复制、不挂载、不产出镜像
#   --keep        保留临时解包目录，便于排查
#   --allow-ver   允许包版本与期望(1.0.10 / 2.0.2)不一致（仍会按包内清单落位）
#
# 沙盒自测（不碰镜像，只验清单与落点）：
#   S2MK_ROOT=/tmp/box/root S2MK_BOOT=/tmp/box/boot \
#       bash S2镜像制作-1.2.5.sh <底图占位> <base.run> --model 3 [--fan <包>]
#   （需先手放一份 /tmp/box/boot/fnEnv.txt 当样本）
#
# 例（三种自愈档位，只改数字）：
#   sudo bash S2镜像制作-1.2.5.sh \
#        fnos_arm_r5s_xxxx.img \      # 底图自行下载：https://fnnas.com/download-arm → 友善 NanoPi R5S
#        pkg/s2-base-pkg-1.0.10.run \
#        --model 1 -o fnos_S2_base1010_heal1_202.img
#   …换成 --model 2 → fnos_S2_base1010_heal2_202.img
#   …换成 --model 3 → fnos_S2_base1010_heal3_202.img
#
# 底图不动，只写复制出来的那份；同一脚本可重复跑。
# 退出码：0 成功 / 1 参数或环境 / 2 包体校验失败 / 3 镜像操作失败 / 4 复核失败
# =====================================================================
set -uo pipefail

S2MK_VER='1.2.5'
WANT_BASE_VER='1.0.10'
WANT_HEAL_VER='2.0.2'
HEAL_TIER='b'                   # 由 --model 覆盖
HEAL_RANK=2                     # all=0 a=1 b=2 c=3
MODEL='2'
MODEL_DESC='B 模式：开机一次 + 关机前'
MARK_BASE='#__S2_REF_PAYLOAD_BELOW__'
MARK_HEAL='#__S2_PAYLOAD_BELOW__'
LIB='/var/lib/s2-ref'

WORK="$(mktemp -d "${TMPDIR:-/tmp}/s2mk.XXXXXX")" || { echo "无法建临时目录"; exit 1; }
MNT="$WORK/mnt"
LO=''
OUT_CREATED=0
FAILED=0
KEEP=0
PLAN_ONLY=0
ALLOW_VER=0
SANDBOX=0
[ -n "${S2MK_ROOT:-}" ] && [ -n "${S2MK_BOOT:-}" ] && SANDBOX=1
IMG=''
BASEPKG=''
HEALPKG=''
FANPKG=''
FAN_VER=''
OUT=''

say()  { printf '%s\n' "$*"; }
ok()   { printf '  ✔ %s\n' "$*"; }
warn() { printf '  ⚠ %s\n' "$*" >&2; }
err()  { printf '  ✘ %s\n' "$*" >&2; }
die()  { local rc="$1"; shift; printf '\n❌ %s\n\n' "$*" >&2; FAILED=1; exit "$rc"; }

cleanup() {
    for m in "${MNT_ROOT:-}" "${MNT_BOOT:-}"; do
        [ -n "$m" ] || continue
        mountpoint -q "$m" 2>/dev/null && umount "$m" 2>/dev/null
    done
    [ -n "${LO:-}" ] && losetup -d "$LO" 2>/dev/null
    if [ "$FAILED" = 1 ] && [ "$OUT_CREATED" = 1 ] && [ -n "$OUT" ] && [ -n "$IMG" ] && [ "$OUT" != "$IMG" ]; then
        rm -f "$OUT" 2>/dev/null && printf '已删除未完成的输出镜像：%s\n' "$OUT" >&2
    fi
    [ "$KEEP" = 1 ] || rm -rf "$WORK" 2>/dev/null
    return 0
}
trap cleanup EXIT INT TERM

# ------------------------------------------------------------------ 参数
POS=()
while [ $# -gt 0 ]; do
    case "$1" in
        -o|--out)  [ $# -ge 2 ] || die 1 "-o 需要输出路径"; OUT="$2"; shift 2 ;;
        --plan)    PLAN_ONLY=1; shift ;;
        --keep)    KEEP=1; shift ;;
        --allow-ver) ALLOW_VER=1; shift ;;
        --fan)     [ $# -ge 2 ] || die 1 "--fan 需要风扇温控包路径"; FANPKG="$2"; shift 2 ;;
        --heal)    [ $# -ge 2 ] || die 1 "--heal 需要自愈包路径"; HEALPKG="$2"; shift 2 ;;
        --model)
            [ $# -ge 2 ] || die 1 "--model 需要 1 / 2 / 3"
            case "$2" in
                1) MODEL='1'; HEAL_TIER='a'; HEAL_RANK=1; MODEL_DESC='A 模式：开机一次' ;;
                2) MODEL='2'; HEAL_TIER='b'; HEAL_RANK=2; MODEL_DESC='B 模式：开机一次 + 关机前' ;;
                3) MODEL='3'; HEAL_TIER='c'; HEAL_RANK=3; MODEL_DESC='C 模式：开机一次 + 关机前 + 运行期实时 + 每日巡检' ;;
                *) die 1 "--model 只接受 1 / 2 / 3（收到：$2）；1=A 2=B 3=C，与自愈包菜单一致" ;;
            esac
            shift 2 ;;
        -h|--help) sed -n '2,93p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -v|--version) printf 'S2镜像制作 %s\n' "$S2MK_VER"; exit 0 ;;
        -*)        die 1 "未知参数：$1" ;;
        *)         POS+=("$1"); shift ;;
    esac
done
[ "${#POS[@]}" -ge 2 ] || die 1 "参数不足：需要 <底图.img> <base.run> --model <1|2|3> [-o 输出.img]"
[ "${#POS[@]}" -le 3 ] || die 1 "位置参数最多两个（底图 + base 包），自愈包请用 --heal，档位请用 --model"
IMG="${POS[0]}"; BASEPKG="${POS[1]}"
if [ "${#POS[@]}" -eq 3 ]; then
    # 兼容旧写法：第三个位置参数当自愈包
    [ -n "$HEALPKG" ] && die 1 "自愈包给了两次（位置参数与 --heal）"
    HEALPKG="${POS[2]}"
fi

for c in tar gzip unzip sha256sum md5sum awk sed grep install cp mkdir mktemp stat python3; do
    command -v "$c" >/dev/null 2>&1 || die 1 "缺少命令 $c（python3 用于解析 base 的 manifest.json）"
done
[ -f "$IMG" ] || die 1 "底图不存在：$IMG"
[ -f "$BASEPKG" ] || die 1 "基础包不存在：$BASEPKG"
if [ -z "$HEALPKG" ]; then
    # 不绑版本号：在三个目录里找 S2自愈-*.run，取版本最高者，再由版本闸决定是否放行
    for d in "$(dirname "$BASEPKG")" "$(dirname "$BASEPKG")/pkg" "./pkg"; do
        c=$(ls -1 "$d"/S2自愈-*.run 2>/dev/null | sort -V | tail -n1)
        [ -n "$c" ] && { HEALPKG="$c"; break; }
    done
    [ -n "$HEALPKG" ] || die 1 "没给 --heal，也没在 base 包同目录 / 其下 pkg / ./pkg 找到任何 S2自愈-*.run"
    say "  · 自愈包自动定位：$HEALPKG"
fi
[ -f "$HEALPKG" ] || die 1 "自愈包不存在：$HEALPKG"
if [ -n "$FANPKG" ]; then
    [ -f "$FANPKG" ] || die 1 "风扇温控包不存在：$FANPKG"
    grep -q -- '--stage' "$FANPKG" || die 1 "风扇温控包不支持 --stage：$FANPKG"
    FAN_VER=$(bash "$FANPKG" -v 2>/dev/null | awk '{print $NF}')
    [ -n "$FAN_VER" ] || die 1 "读不出风扇温控包版本：$FANPKG"
fi
if [ "$PLAN_ONLY" = 0 ] && [ "$SANDBOX" = 0 ]; then
    [ "$(id -u)" -eq 0 ] || die 1 "需要 root：sudo bash $0 ..."
    for c in losetup mount umount lsblk sync; do
        command -v "$c" >/dev/null 2>&1 || die 1 "缺少命令 $c"
    done
    [ -n "$OUT" ] || OUT="${IMG%.img}.heal${MODEL}.img"   # 1/2/3 即档位
    [ "$OUT" = "$IMG" ] && die 1 "输出不能等于底图（会毁掉原镜像）"
    case "$OUT" in /*) ;; *) OUT="$(pwd)/$OUT" ;; esac
    mkdir -p "$(dirname "$OUT")" || die 1 "输出目录不可用：$(dirname "$OUT")"
fi

# ------------------------------------------------------------------ 1. 校验并解包
say ""
say "=== 1. 包体校验 ==="

# ---- 1a. 基础包：尾部是 raw zip（唯一真源），另有 base64 备份，这里只认二进制尾
BASE_VER=$(grep -m1 -a "^VER=" "$BASEPKG" | sed -E "s/^VER=['\"]?//; s/['\"]$//" || true)
ZIPNAME=$(grep -m1 -a "^ZIPNAME=" "$BASEPKG" | sed -E "s/^ZIPNAME=['\"]?//; s/['\"]$//" || true)
RUNNAME=$(grep -m1 -a "^RUNNAME=" "$BASEPKG" | sed -E "s/^RUNNAME=['\"]?//; s/['\"]$//" || true)
ZIP_SHA=$(grep -m1 -a "^ZIP_SHA256=" "$BASEPKG" | sed -E "s/^ZIP_SHA256=['\"]?//; s/['\"]$//" || true)
[ -n "$BASE_VER" ] && [ -n "$ZIPNAME" ] && [ -n "$RUNNAME" ] && [ -n "$ZIP_SHA" ] \
    || die 2 "基础包头部缺少 VER/ZIPNAME/RUNNAME/ZIP_SHA256，不是可嵌镜像的 base 包"
if [ "$BASE_VER" != "$WANT_BASE_VER" ] && [ "$ALLOW_VER" = 0 ]; then
    die 2 "基础包版本是 $BASE_VER，期望 $WANT_BASE_VER；确认要用请加 --allow-ver"
fi
BL=$(grep -an "^${MARK_BASE}$" "$BASEPKG" | head -n1 | cut -d: -f1 || true)
[ -n "$BL" ] || die 2 "基础包找不到 $MARK_BASE 分界标记（文件被截断？）"
tail -n +$((BL + 1)) "$BASEPKG" > "$WORK/ref.zip" || die 2 "基础包 payload 截取失败"
ACT_ZIP_SHA=$(sha256sum "$WORK/ref.zip" | awk '{print $1}')
[ "$ACT_ZIP_SHA" = "$ZIP_SHA" ] || die 2 "基础包 payload 指纹不符（实际 ${ACT_ZIP_SHA:0:16}… / 期望 ${ZIP_SHA:0:16}…）"
ok "基础包 $BASE_VER  payload ${ACT_ZIP_SHA:0:12}…  $(stat -c '%s' "$WORK/ref.zip") B"
mkdir -p "$WORK/active"
unzip -qq -o "$WORK/ref.zip" -d "$WORK/active" || die 2 "参考库解压失败"
[ -f "$WORK/active/manifest.json" ] || die 2 "参考库缺 manifest.json"
ok "参考库解包：$(ls -1 "$WORK/active" | tr '\n' ' ')"

# ---- 1b. 自愈包：PAYLOAD_SHA256 + tar.gz
HEAL_VER=$(grep -m1 -a "^#S2PKG:" "$HEALPKG" | sed -E 's/.*ver=([^ ]+).*/\1/' || true)
[ -n "$HEAL_VER" ] || die 2 "自愈包头部没有 #S2PKG 自描述，无法确认版本"
if [ "$HEAL_VER" != "$WANT_HEAL_VER" ] && [ "$ALLOW_VER" = 0 ]; then
    die 2 "自愈包版本是 $HEAL_VER，期望 $WANT_HEAL_VER；确认要用请加 --allow-ver"
fi
HL=$(grep -an "^${MARK_HEAL}$" "$HEALPKG" | head -n1 | cut -d: -f1 || true)
[ -n "$HL" ] || die 2 "自愈包找不到 $MARK_HEAL 分界标记"
HEXP=$(grep -am1 -E "^PAYLOAD_SHA256=['\"]" "$HEALPKG" | sed -E "s/^PAYLOAD_SHA256=['\"]//; s/['\"]$//" || true)
[ -n "$HEXP" ] || die 2 "自愈包头部没有 PAYLOAD_SHA256"
tail -n +$((HL + 1)) "$HEALPKG" > "$WORK/heal.tar.gz" || die 2 "自愈包 payload 截取失败"
HACT=$(sha256sum "$WORK/heal.tar.gz" | awk '{print $1}')
[ "$HACT" = "$HEXP" ] || die 2 "自愈包 payload 指纹不符（实际 ${HACT:0:16}… / 期望 ${HEXP:0:16}…）"
mkdir -p "$WORK/heal"
tar -xzf "$WORK/heal.tar.gz" -C "$WORK/heal" || die 2 "自愈包解包失败"
[ -f "$WORK/heal/install.manifest" ] || die 2 "自愈包 payload 里没有 install.manifest"
ok "自愈包 $HEAL_VER  payload ${HACT:0:12}…  档位 $MODEL = $MODEL_DESC（tier<=$HEAL_TIER）"

# ------------------------------------------------------------------ 2. 计划
say ""
say "=== 2. 落点计划 ==="

# ---- 2a. base：完全按包内 manifest.json 驱动，不在这里硬编码落点
mf_rows() {
    python3 - "$1" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
print((d.get("name", "?") + "\t" + str(d.get("ver", "?"))))
for f in d["files"]:
    print("\t".join([f.get("action", "-"), f.get("src", "-"), f.get("dst", "-"),
                     f.get("mode", "-"), f.get("sha256", "-"), f.get("key", "-"),
                     f.get("value", "-"), f.get("unit", "-"), f.get("target", "-")]))
PY
}
mf_rows "$WORK/active/manifest.json" > "$WORK/base.tsv" || die 2 "解析 base manifest.json 失败"
BASE_HEAD=$(head -n1 "$WORK/base.tsv")
BASE_JSON_VER=$(printf '%s' "$BASE_HEAD" | cut -f2)
[ "$BASE_JSON_VER" = "$BASE_VER" ] || die 2 "基础包头部 VER=$BASE_VER 与库内 manifest.json ver=$BASE_JSON_VER 不一致"
BASE_COPY=0; BASE_SET=0; BASE_EN=0
while IFS=$'\t' read -r act src dst mode sha key val unit tgt; do
    [ -n "${act:-}" ] || continue
    case "$act" in
        copy)    [ -f "$WORK/active/$src" ] || die 2 "参考库缺源文件：$src"
                 a=$(sha256sum "$WORK/active/$src" | awk '{print $1}')
                 [ "$a" = "$sha" ] || die 2 "参考库源文件指纹不符：$src（$a ≠ $sha）"
                 say "  copy    $dst  ($mode, ${sha:0:12}…)"
                 BASE_COPY=$((BASE_COPY + 1)) ;;
        setkey)  say "  setkey  $dst  $key=$val"
                 BASE_SET=$((BASE_SET + 1)) ;;
        enable)  say "  enable  $tgt.wants/$unit"
                 BASE_EN=$((BASE_EN + 1)) ;;
        *)       die 2 "base manifest.json 出现未知 action：$act" ;;
    esac
done < <(tail -n +2 "$WORK/base.tsv")

# ---- 2b. 自愈：tier<=<档位> 的 file 行，同路径取最高档（与包内 apply.sh 的 awk 口径一致）
awk -F'\t' -v T="$HEAL_RANK" '
    function rk(s){ if(s=="all")return 0; if(s=="a")return 1; if(s=="b")return 2; if(s=="c")return 3; return 99 }
    $0 !~ /^#/ && $1=="file" {
        r = rk($2); p = $3
        if (r <= T) {
            if (!(p in keep) || r > keep[p]) { keep[p]=r; src[p]=$4; md[p]=$5 }
        }
    }
    END { for (p in keep) printf "file\t%s\t%s\t%s\n", p, src[p], md[p] }
' "$WORK/heal/install.manifest" | sort > "$WORK/heal_files.tsv"
awk -F'\t' -v T="$HEAL_RANK" '
    function rk(s){ if(s=="all")return 0; if(s=="a")return 1; if(s=="b")return 2; if(s=="c")return 3; return 99 }
    $0 !~ /^#/ && $1=="enable" { if (rk($2) <= T) printf "enable\t%s\t%s\n", $3, $4 }
' "$WORK/heal/install.manifest" | sort -u > "$WORK/heal_en.tsv"
awk -F'\t' -v T="$HEAL_RANK" '
    function rk(s){ if(s=="all")return 0; if(s=="a")return 1; if(s=="b")return 2; if(s=="c")return 3; return 99 }
    $0 !~ /^#/ && ( ($1=="start" && T<3) || $1=="dep" ) { printf "%s\t%s\t%s\n", $1, $2, $3 }
' "$WORK/heal/install.manifest" > "$WORK/heal_skip.tsv"

[ "$(wc -l < "$WORK/heal_files.tsv")" -gt 0 ] || die 2 "自愈清单在 tier<=$HEAL_TIER 下没有任何 file 行"
while IFS=$'\t' read -r _ p s m; do
    [ -f "$WORK/heal/files/$s" ] || die 2 "自愈包缺素材：files/$s"
    say "  file    $p  ($m, 源 $s)"
done < "$WORK/heal_files.tsv"
while IFS=$'\t' read -r _ t u; do
    say "  enable  $t.wants/$u"
done < "$WORK/heal_en.tsv"
while IFS=$'\t' read -r k t n; do
    [ -n "${k:-}" ] || continue
    if [ "$k" = "start" ]; then
        say "  skip    start $t（C 模式动作，第 $MODEL 档不执行）"
    else
        say "  skip    dep $t（装机期依赖，已由镜像内 $LIB 满足）"
    fi
done < "$WORK/heal_skip.tsv"

say ""
say "  合计：base 文件 $BASE_COPY 项 / setkey $BASE_SET 项 / enable $BASE_EN 条"
say "        自愈 $(wc -l < "$WORK/heal_files.tsv") 项 / enable $(wc -l < "$WORK/heal_en.tsv") 条"
say "  风扇温控：随 base $BASE_VER 落地（6 个文件 + 两个 timer 自启，含 85℃ 热降频兜底），conf 不嵌"
say "    file    /usr/local/sbin/s2-fan-hdd.sh (755)"
say "    file    /etc/systemd/system/s2-fan-hdd.service"
say "    file    /etc/systemd/system/s2-fan-hdd.timer"
say "    enable  timers.target.wants/s2-fan-hdd.timer"
if [ -n "$FANPKG" ]; then
    say ""
    say "--- 风扇温控覆盖包 $FAN_VER（--fan，会覆盖 base 内建三件） ---"
    say "  file    /usr/local/sbin/s2-fan-hdd.sh"
    say "  file    /etc/systemd/system/s2-fan-hdd.service"
    say "  file    /etc/systemd/system/s2-fan-hdd.timer"
    say "  enable  timers.target.wants/s2-fan-hdd.timer"
fi

if [ "$PLAN_ONLY" = 1 ]; then
    say ""
    say "=== --plan：只验包与计划，未碰镜像 ==="
    exit 0
fi

# ------------------------------------------------------------------ 3. 复制底图 + 挂载
say ""
say "=== 3. 复制底图 ==="
MNT_ROOT=''
MNT_BOOT=''
if [ "$SANDBOX" = 1 ]; then
    say "  （沙盒模式：只落盘，不复制镜像、不 losetup、不 mount）"
    MNT_ROOT="$S2MK_ROOT"; MNT_BOOT="$S2MK_BOOT"
    mkdir -p "$MNT_ROOT" "$MNT_BOOT" || die 1 "沙盒目录不可用：$MNT_ROOT / $MNT_BOOT"
    [ -f "$MNT_BOOT/fnEnv.txt" ] || die 1 "沙盒里缺 $MNT_BOOT/fnEnv.txt，先放一份 fnEnv 样本再自测"
    say "  root=$MNT_ROOT  boot=$MNT_BOOT"
else
say "  $IMG"
say "  → $OUT"
cp --reflink=auto "$IMG" "$OUT" 2>/dev/null || cp "$IMG" "$OUT" || die 3 "复制镜像失败（空间不够？）"
OUT_CREATED=1
chmod 644 "$OUT" 2>/dev/null || true
sync

say ""
say "=== 4. loop 挂载 ==="
LO=$(losetup -f --show -P "$OUT") || die 3 "losetup 失败"
sleep 1
BOOTP=''; ROOTP=''
for p in "$LO"p*; do
    [ -b "$p" ] || continue
    fs=$(lsblk -no FSTYPE "$p" 2>/dev/null | head -n1)
    case "$fs" in
        ext4)  [ -z "$BOOTP" ] && BOOTP="$p" ;;
        btrfs) [ -z "$ROOTP" ] && ROOTP="$p" ;;
    esac
done
[ -n "$BOOTP" ] && [ -n "$ROOTP" ] || die 3 "识别不了 boot(ext4)/root(btrfs)：$(lsblk -no NAME,FSTYPE "$LO")"
say "  boot=$BOOTP  root=$ROOTP"
MNT_ROOT="$MNT/root"; MNT_BOOT="$MNT/boot"
mkdir -p "$MNT_ROOT" "$MNT_BOOT"
mount -o rw "$BOOTP" "$MNT_BOOT" || die 3 "挂 boot 分区失败"
mount -o rw "$ROOTP" "$MNT_ROOT" || die 3 "挂 root 分区失败"
[ -f "$MNT_BOOT/fnEnv.txt" ] || die 3 "镜像里没有 /boot/fnEnv.txt —— 不是 fnOS ARM 底图，拒绝打包"
fi

bad=0
# dst(运行时绝对路径) → 镜像内真实路径
map_dst() {
    case "$1" in
        /boot)   printf '' ; return 1 ;;
        /boot/*) printf '%s' "$MNT_BOOT${1#/boot}" ;;
        /*)      printf '%s' "$MNT_ROOT$1" ;;
        *)       return 1 ;;
    esac
}
link_unit() {
    local tgt="$1" unit="$2"
    mkdir -p "$MNT_ROOT/etc/systemd/system/${tgt}.wants" || return 1
    ln -sfn "/etc/systemd/system/${unit}" "$MNT_ROOT/etc/systemd/system/${tgt}.wants/${unit}"
}

# ------------------------------------------------------------------ 5. 写 base 运行态
say ""
say "=== 5. 写 base 运行态（$LIB） ==="
mkdir -p "$MNT_ROOT$LIB"
install -m 444 "$WORK/ref.zip" "$MNT_ROOT$LIB/$ZIPNAME" || die 3 "库 zip 落盘失败"
ok "$LIB/$ZIPNAME  444  $(stat -c '%s' "$MNT_ROOT$LIB/$ZIPNAME") B"
install -m 644 "$BASEPKG" "$MNT_ROOT$LIB/$RUNNAME" || die 3 "库内安装器落盘失败"
ok "$LIB/$RUNNAME  644  $(stat -c '%s' "$MNT_ROOT$LIB/$RUNNAME") B"
rm -rf "$MNT_ROOT$LIB/active"
mkdir -p "$MNT_ROOT$LIB/active"
cp -a "$WORK/active/." "$MNT_ROOT$LIB/active/" || die 3 "active 解包态落盘失败"
ok "$LIB/active/  manifest.json + $(ls -1 "$WORK/active/files" 2>/dev/null | wc -l) 个素材"

say ""
say "=== 6. 写 base 落点 ==="
while IFS=$'\t' read -r act src dst mode sha key val unit tgt; do
    [ -n "${act:-}" ] || continue
    case "$act" in
        copy)
            t="$(map_dst "$dst")" || { err "非法路径 $dst"; bad=$((bad+1)); continue; }
            mkdir -p "$(dirname "$t")"
            # boot 分区是启动面：原文件先留一份 .orig-bak，回退不必重刷底图
            case "$dst" in
                /boot/*)
                    if [ -f "$t" ] && [ ! -f "${t}.orig-bak" ]; then
                        cp -a "$t" "${t}.orig-bak" && ok "原版留档 $dst.orig-bak"
                    fi ;;
                *)
                    [ -f "$t" ] && warn "覆盖已有 $dst" ;;
            esac
            install -m "${mode:-644}" "$WORK/active/$src" "$t" || { err "写入失败 $dst"; bad=$((bad+1)); continue; }
            ok "$dst  $(stat -c '%a %s' "$t")" ;;
        setkey)
            f="$(map_dst "$dst")" || { err "非法路径 $dst"; bad=$((bad+1)); continue; }
            [ -f "$f" ] || { err "缺 $dst"; bad=$((bad+1)); continue; }
            if grep -q "^${key}=" "$f"; then
                sed -i "s|^${key}=.*|${key}=${val}|" "$f" || { err "改写 $dst 失败"; bad=$((bad+1)); continue; }
            else
                printf '\n%s=%s\n' "$key" "$val" >> "$f" || { err "追加 $dst 失败"; bad=$((bad+1)); continue; }
            fi
            ok "$dst  $(grep -m1 "^${key}=" "$f")" ;;
        enable)
            link_unit "${tgt:-multi-user.target}" "$unit" || { err "建链接失败 $unit"; bad=$((bad+1)); continue; }
            ok "${tgt:-multi-user.target}.wants/$unit" ;;
    esac
done < <(tail -n +2 "$WORK/base.tsv")

# ------------------------------------------------------------------ 7. 写自愈（--model $MODEL → tier $HEAL_TIER）
say ""
say "=== 7. 写自愈 $HEAL_VER（档位 $MODEL = $MODEL_DESC，tier<=$HEAL_TIER） ==="
while IFS=$'\t' read -r _ p s m; do
    t="$(map_dst "$p")" || { err "非法路径 $p"; bad=$((bad+1)); continue; }
    mkdir -p "$(dirname "$t")"
    install -m "$m" "$WORK/heal/files/$s" "$t" || { err "写入失败 $p"; bad=$((bad+1)); continue; }
    ok "$p  $(stat -c '%a %s' "$t")"
done < "$WORK/heal_files.tsv"

# 7b. enable：先按 manifest 建链，再补齐 unit [Install] WantedBy 里多出来的腿
#     （B 档 .b 单元 WantedBy=multi-user.target shutdown.target，只信 manifest 会漏掉关机那条腿；
#      A 档只有 multi-user 一条，C 档另加 .path/.timer 的腿，同一段代码按单元自身 [Install] 补齐）
while IFS=$'\t' read -r _ tgt unit; do
    link_unit "$tgt" "$unit" || { err "建链接失败 $unit"; bad=$((bad+1)); }
done < "$WORK/heal_en.tsv"

while IFS=$'\t' read -r _ p s m; do
    case "$p" in
        /etc/systemd/system/*) ;;
        *) continue ;;
    esac
    unit="$(basename "$p")"
    t="$(map_dst "$p")"
    [ -f "$t" ] || continue
    for wb in $(sed -n '/^\[Install\]/,/^\[/p' "$t" | sed -n 's/^WantedBy=//p'); do
        link_unit "$wb" "$unit" && ok "补腿 ${wb}.wants/$unit"
    done
done < "$WORK/heal_files.tsv"

# 7c. 风扇温控（可选）：交给该包自己的 --stage 落盘，避免两份实现
if [ -n "$FANPKG" ]; then
    say ""
    say "=== 7c. 风扇温控 $FAN_VER（HDD+SoC） ==="
    if bash "$FANPKG" --stage "$MNT_ROOT"; then
        ok "风扇温控落盘完成"
    else
        err "风扇温控落盘失败"; bad=$((bad+1))
    fi
fi

# 7d. 镜像身份戳：排查时一眼看出这张图是哪次、用哪个包做的
{
    printf '# 由 S2镜像制作-%s.sh 生成，请勿手改\n' "$S2MK_VER"
    printf 'SCRIPT_VER=%s\n' "$S2MK_VER"
    printf 'BUILT=%s\n' "$(date '+%Y-%m-%d %H:%M:%S %z')"
    printf 'BASE_VER=%s\n' "$BASE_VER"
    printf 'BASE_ZIP=%s\n' "$ZIPNAME"
    printf 'BASE_ZIP_SHA256=%s\n' "$ZIP_SHA"
    printf 'BASE_RUN=%s\n' "$RUNNAME"
    printf 'BASE_RUN_SHA256=%s\n' "$(sha256sum "$BASEPKG" | awk '{print $1}')"
    printf 'HEAL_VER=%s\n' "$HEAL_VER"
    printf 'HEAL_MODEL=%s\n' "$MODEL"
    printf 'HEAL_MODEL_NAME=%s\n' "$MODEL_DESC"
    printf 'HEAL_TIER=%s\n' "$HEAL_TIER"
    printf 'HEAL_PAYLOAD_SHA256=%s\n' "$HEXP"
    printf 'FAN_VER=%s\n' "${FAN_VER:-base-${BASE_VER}内建}"
    printf 'FAN_CONF=%s\n' "/etc/s2-fan-hdd.conf（不嵌；引擎只读不生成，要改曲线请手建）"
    printf 'BASE_IMG=%s\n' "$(basename "$IMG")"
} > "$MNT_ROOT/etc/s2-img-build.conf" || { err "写 /etc/s2-img-build.conf 失败"; bad=$((bad+1)); }
ok "/etc/s2-img-build.conf"

sync

# ------------------------------------------------------------------ 8. 复核
say ""
say "=== 8. 产物复核 ==="
while IFS=$'\t' read -r act src dst mode sha key val unit tgt; do
    [ -n "${act:-}" ] || continue
    case "$act" in
        copy)    t="$(map_dst "$dst")"
                 a=$(sha256sum "$t" 2>/dev/null | awk '{print $1}')
                 if [ "$a" = "$sha" ]; then ok "${sha:0:12}…  $dst"
                 else err "指纹不符 $dst（${a:0:12}… ≠ ${sha:0:12}…）"; bad=$((bad+1)); fi ;;
        setkey)  f="$(map_dst "$dst")"
                 v=$(grep -m1 "^${key}=" "$f" 2>/dev/null | cut -d= -f2-)
                 if [ "$v" = "$val" ]; then ok "$key=$val"
                 else err "$dst 的 $key=${v:-<缺>}，应为 $val"; bad=$((bad+1)); fi ;;
        enable)  l="$MNT_ROOT/etc/systemd/system/${tgt:-multi-user.target}.wants/$unit"
                 if [ -L "$l" ]; then ok "${tgt:-multi-user.target}.wants/$unit"
                 else err "缺链接 $l"; bad=$((bad+1)); fi ;;
    esac
done < <(tail -n +2 "$WORK/base.tsv")

while IFS=$'\t' read -r _ p s m; do
    t="$(map_dst "$p")"
    if [ -f "$t" ] && cmp -s "$WORK/heal/files/$s" "$t"; then ok "自愈 $p"
    else err "自愈 $p 内容不符或缺失"; bad=$((bad+1)); fi
done < "$WORK/heal_files.tsv"

for l in multi-user.target shutdown.target; do
    lf="$MNT_ROOT/etc/systemd/system/${l}.wants/s2-heal-base.service"
    if [ -L "$lf" ]; then ok "${l}.wants/s2-heal-base.service"
    else err "缺链接 ${l}.wants/s2-heal-base.service"; bad=$((bad+1)); fi
done

if [ -f "$MNT_ROOT$LIB/active/manifest.json" ]; then ok "$LIB/active/manifest.json"; else err "缺 $LIB/active/manifest.json"; bad=$((bad+1)); fi
[ -f "$MNT_ROOT$LIB/$ZIPNAME" ] && ok "$LIB/$ZIPNAME" || { err "缺 $LIB/$ZIPNAME"; bad=$((bad+1)); }
[ -f "$MNT_ROOT$LIB/$RUNNAME" ] && ok "$LIB/$RUNNAME" || { err "缺 $LIB/$RUNNAME"; bad=$((bad+1)); }

for f in "$MNT_ROOT/usr/local/sbin/s2-fan-hdd.sh" \
         "$MNT_ROOT/etc/systemd/system/s2-fan-hdd.service" \
         "$MNT_ROOT/etc/systemd/system/s2-fan-hdd.timer"; do
    if [ -f "$f" ]; then ok "风扇 ${f#$MNT_ROOT}"
    else err "缺风扇文件 ${f#$MNT_ROOT}"; bad=$((bad+1)); fi
done
ft="$MNT_ROOT/etc/systemd/system/timers.target.wants/s2-fan-hdd.timer"
if [ -L "$ft" ]; then ok "timers.target.wants/s2-fan-hdd.timer"
else err "缺链接 timers.target.wants/s2-fan-hdd.timer"; bad=$((bad+1)); fi
if bash -n "$MNT_ROOT/usr/local/sbin/s2-fan-hdd.sh" 2>/dev/null; then ok "s2-fan-hdd.sh 语法"
else err "s2-fan-hdd.sh 语法错误"; bad=$((bad+1)); fi
if [ -f "$MNT_ROOT/etc/s2-fan-hdd.conf" ]; then
    err "镜像里出现了 /etc/s2-fan-hdd.conf：conf 不进包（用户手调不许被覆盖），请查 base 包"
    bad=$((bad+1))
else
    ok "不嵌 /etc/s2-fan-hdd.conf（引擎只 source 不生成，需用户手建）"
fi

if [ "$bad" -gt 0 ]; then
    die 4 "复核失败：$bad 项缺失或写入失败，已删除产物，不留半成品"
fi

# ------------------------------------------------------------------ 收尾
if [ -n "${LO:-}" ]; then
    umount "$MNT_ROOT" || die 3 "卸载 root 失败"
    umount "$MNT_BOOT" || die 3 "卸载 boot 失败"
    losetup -d "$LO" || die 3 "解除 loop 失败"
    LO=''
    sync
fi
say ""
say "=== 完成 ==="
if [ -n "${OUT:-}" ] && [ -f "${OUT:-}" ]; then
    say "  产物: $OUT  ($(stat -c '%s' "$OUT") B)"
    say "  sha256: $(sha256sum "$OUT" | awk '{print $1}')"
    say "  底图: $IMG （未改动）"
else
    say "  沙盒产物: root=$MNT_ROOT  boot=$MNT_BOOT（未产出镜像）"
fi
say ""
say "  刷机后自检："
say "    systemctl status s2-heal-base.service      # 自愈第 $MODEL 档（$MODEL_DESC）"
if [ "$MODEL" = '3' ]; then
    say "    systemctl status s2-heal-watch.path        # 3 档：运行期监视"
    say "    systemctl list-timers s2-heal-audit.timer  # 3 档：只读巡检"
fi
say "    /usr/local/sbin/s2-heal.sh --status        # base 十项（含风扇三件）+ 自愈一致性"
say "    cat /boot/fnEnv.txt | grep fdtfile"
say "    ls /var/lib/s2-ref/                        # 库在，未来换代装新包即可"
if [ -n "$FANPKG" ]; then
    say "    systemctl start s2-fan-hdd.service            # 风扇：立刻按 SoC+HDD 算一次档位"
    say "    cat /var/log/s2-fan-hdd.log              # 每次调节的曲线与依据"
fi
say ""
say "  回退：直接重刷底图；boot 面被改的原文件已留 <名>.orig-bak，root 面只新增文件（遇到覆盖会打印提示）。"
exit 0
