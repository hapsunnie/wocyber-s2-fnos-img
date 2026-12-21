# -*- coding: utf-8 -*-
"""build_base_pkg.py —— s2-base-pkg 基础包：参考库 .zip + 交互式安装 .run

产物：
    out/s2-ref-base-1.0.1.zip       参考库（唯一真源，供人工核对/分发）
    out/s2-base-pkg-1.0.1.run         交互式安装器（内嵌同一份 zip）

设计约束（来自现场证据）：
  · fnEnv.txt 只能 setkey，不能整文件覆盖 —— kernelfile=vmlinuz-... 随 OTA 换内核
  · 参考库落 /var/lib/s2-ref（eMMC root btrfs），不碰 /vol1
  · 装/修/降一律幂等；一经部署不可卸载，只允许升级或回退到 archive 旧库

1.0.1 变更：
  · 移除「一致性守卫」整条线（s2-ref-guard.service + s2-ref-restore.sh + --with-guard）
    它与自愈 B 模式完全同构（multi-user.target + shutdown.target 各调一次库内 .run --apply），
    职责移交自愈 A/B/C，base 只做「基石 + 优化」的落地，不再承担任何自愈职能。

1.0.8 变更：
  · 修 /boot 只读残留：判据从 grep -q 'ro'（会被 fstab 的 errors=remount-ro 误命中）
    改成按逗号切开、整项 -qx 'ro'；并去掉「写完后回挂只读」那一步 ——
    fnOS 的 fstab 本来就是 rw，OTA 装内核要往 /boot 写，回挂只读会让 OTA 直接
    Read-only file system 失败。

1.0.9 变更：
  · dtb 升版 r2 → r3（启动面按修订号绑定，不在 r2 文件名下换内容）：
    文件名 rk3568-wocyber-s2-r2.dtb → rk3568-wocyber-s2-r3.dtb，fnEnv 的 fdtfile 同步指 r3；
    旧的 r2 dtb 留在盘上（启动面不做删除），fdtfile 一旦指 r3 它就不再被加载。
  · r3 相对 r2 改两处板级字符串（温控之外一字节未动）：
    根节点 compatible 首项 rockchip,rk3568-witxiaohui-s2 → rockchip,rk3568-wocyber-s2，
    model "Rockchip RK3568 WITXIAOHUI S2 Board NAS" → "…WOCYBER S2 Board NAS"。
    另两项 compatible（onethingtech,onethingcloud-oec 稳定 MAC 白名单 / rockchip,rk3568）
    保持不变；该步 dtb 由 74788 B → 74784 B（compatible 值 80→76 字节槽）。
  · 温控分档与管家曲线对齐（两条控制路径同一组锚点，不再是兜底比主控激进）：
    trips 62 / 70 / 75 / 80 ℃（active，回差统一 2000）+ 85 ℃ passive（DVFS 降频）
    + 95 ℃ critical；cooling-maps 改为单档映射：62 ℃→1 档（30%）、70 ℃→2 档（50%）、75 ℃→4 档（88%）、
    80 ℃→5 档（100%）。cooling-levels 保持 0/76/128/178/224/255 不变（30% 为实测
    最优静音档，25% 即可可靠起转）。dtb 由 74784 B → 75112 B：新增 cpu_alert2(75 ℃)/cpu_alert3(80 ℃)
    与 map3/map4 三个节点、10 个属性，其余属性逐字节一致。

1.0.10 变更：
  · 85 ℃ 热降频补上（内核侧缺失，用户态补）：本机内核 CONFIG_CPU_THERMAL=y 但
    CONFIG_CPU_FREQ_THERMAL 未开，cpufreq cooling device 从未注册，dtb 里 85 ℃
    passive map 无设备可绑、永远不会降频。引擎新增 cap_apply()，按 SoC 温度分级
    写 policy0/scaling_max_freq：85 ℃→1416000 / 88 ℃→1104000 / 90 ℃→816000 /
    92 ℃→408000，降到 82 ℃ 及以下才恢复满频（3 ℃ 回差），只在变化时写一次。
  · 引擎新增心跳 /run/s2-fan-hdd.alive（每次 timer 拍写一次）。
  · 新增 fail-safe 三件：s2-thermal-cap-guard.sh + .service + .timer（OnBootSec=60 /
    OnUnitActiveSec=30）。计时器停摆或引擎被杀导致限频残留时，心跳陈旧 >90 s 且
    max_freq 仍低于 cpuinfo_max_freq，就把上限还回去（脚本无参可手跑 restore）。
  · 曲线 conf 仍不进包：CAP_* 全部带内建默认值，装机即可用；要改走手建 conf。

用法：
    python build_base_pkg.py            # 构建 + 自验
    python build_base_pkg.py --check    # 只校验已产出的 .run
"""
import hashlib
import io
import json
import os
import sys
import tarfile  # noqa: F401  (保留：便于将来换 tar 载体)
import zipfile

VER = "1.0.10"
MARKER = "#__S2_REF_PAYLOAD_BELOW__"
ZIP_NAME = "s2-ref-base-%s.zip" % VER
RUN_NAME = "s2-base-pkg-%s.run" % VER
LIB = "/var/lib/s2-ref"

SELF = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(SELF, "src", "files")
OUT = os.path.join(SELF, "out")

DTB = "rk3568-wocyber-s2-r3.dtb"
BOARD = "board.json"
RTC = "s2-rtc-first.conf"
SCSI = "scsi-rescan.service"
FNENV_REF = "fnEnv.reference.txt"

# 1.0.5：HDD+SoC 风扇温控进基础包（刚需）。conf 不进包 —— 引擎内建默认值，
# 引擎只 source、不生成；要改曲线由用户手建，自愈不回写。
FAN_SH = "s2-fan-hdd.sh"
FAN_SVC = "s2-fan-hdd.service"
FAN_TMR = "s2-fan-hdd.timer"

# 1.0.10：85 ℃ 热降频的 fail-safe 三件（引擎 cap_apply 的心跳守护）
CAP_G = "s2-thermal-cap-guard.sh"
CAP_GSVC = "s2-thermal-cap-guard.service"
CAP_GTMR = "s2-thermal-cap-guard.timer"

DTB_DST = "/boot/dtb/rockchip/" + DTB
BOARD_DST = "/boot/board.json"
FNENV_DST = "/boot/fnEnv.txt"
RTC_DST = "/etc/modules-load.d/" + RTC
SCSI_DST = "/etc/systemd/system/" + SCSI
FAN_SH_DST = "/usr/local/sbin/" + FAN_SH
FAN_SVC_DST = "/etc/systemd/system/" + FAN_SVC
FAN_TMR_DST = "/etc/systemd/system/" + FAN_TMR
CAP_G_DST = "/usr/local/sbin/" + CAP_G
CAP_GSVC_DST = "/etc/systemd/system/" + CAP_GSVC
CAP_GTMR_DST = "/etc/systemd/system/" + CAP_GTMR
UNIT = SCSI
TMR_UNIT = FAN_TMR
FDTFILE_VALUE = "rockchip/" + DTB

# 真源指纹闸：任何一项对不上就拒绝出包
EXPECT = {
    DTB: (75112, "eb88248523ea13d2713608d480764f5d5891f68dd9491f9d7c32127b8189e490"),
    BOARD: (94, "2d28a64fca119aec8f09ab577082a452c066308db48f6c762fe04f4cd8b891c9"),
    RTC: (306, "072d55318d3a0acd2dfa82a79e00d2a837dceaa8d58de0f47dfa7635e69d2f3d"),
    SCSI: (814, "e194ac5baa841215b707040cd1892710c88f515aeee750dbaeb956d62c90e9a6"),
    # 以下三项必须与 S2风扇温控-1.2.4.sh 的 --stage 输出逐字节一致（唯一真源闸）
    FAN_SH: (16416, "fbc6433ef4249c38f25b103be124656ba1a076fb672c4b1cf70bad0f8558bdd4"),
    FAN_SVC: (183, "0cdca7b41b25753681291993b9f34d67155e9dd158f30a389b8217e021cd0f2d"),
    FAN_TMR: (161, "503c300231969ba43a8202a53bf9003a56dd4c6307957a194da9933eb0647c49"),
    # 1.0.10：热降频 fail-safe 三件，与真机 2026-12-22 验证版逐字节一致
    CAP_G: (1661, "5944aca1d57ffbc1bb44d05582e920c90ef70692028b4cf84bae5e15eaeb06e1"),
    CAP_GSVC: (190, "daeb23e48b30a2f4a2f04f896ccfa13b003326e44182e4a4fff6ec5e03daaa6c"),
    CAP_GTMR: (166, "3ffd13da3170fbd0e71448763a412f726e4286e9048a4a9a849a40bb0f7f1d27"),
}

MTIME = (2026, 1, 1, 0, 0, 0)


def die(m):
    sys.stderr.write("\n❌ %s\n\n" % m)
    sys.exit(1)


def say(s=""):
    print(s, flush=True)


def sha_file(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for c in iter(lambda: f.read(1 << 20), b""):
            h.update(c)
    return h.hexdigest()


def check_sources():
    errs = []
    for name, (size, sha) in EXPECT.items():
        p = os.path.join(SRC, name)
        if not os.path.isfile(p):
            errs.append("缺文件 %s" % name)
            continue
        if os.path.getsize(p) != size:
            errs.append("%s 尺寸 %d ≠ 期望 %d" % (name, os.path.getsize(p), size))
        if sha_file(p) != sha:
            errs.append("%s sha256 不符：%s" % (name, sha_file(p)))
    ref = os.path.join(SRC, FNENV_REF)
    if not os.path.isfile(ref):
        errs.append("缺审计副本 %s" % FNENV_REF)
    return errs


def manifest():
    rows = [
        dict(action="copy", src="files/" + DTB, dst=DTB_DST, mode="644",
             sha256=EXPECT[DTB][1], size=EXPECT[DTB][0],
             note="r3 定制 DTB（thermal 62/70/75/80 四阶 + passive85 + crit95、hw-tshut105、风扇 30%~100%）"),
        dict(action="copy", src="files/" + BOARD, dst=BOARD_DST, mode="644",
             sha256=EXPECT[BOARD][1], size=EXPECT[BOARD][0],
             note="主板描述改成 wocyber 口径，只留 model + 空 led"),
        dict(action="setkey", dst=FNENV_DST, key="fdtfile", value=FDTFILE_VALUE,
             note="只改 fdtfile 一行，保留 kernelfile/extraargs/verbosity/console"),
        dict(action="copy", src="files/" + RTC, dst=RTC_DST, mode="644",
             sha256=EXPECT[RTC][1], size=EXPECT[RTC][0],
             note="modules-load 阶段抢先加载 rtc_hym8563，退出 udev 竞态"),
        dict(action="copy", src="files/" + SCSI, dst=SCSI_DST, mode="644",
             sha256=EXPECT[SCSI][1], size=EXPECT[SCSI][0], note="开机扫 SCSI 总线"),
        dict(action="copy", src="files/" + FAN_SH, dst=FAN_SH_DST, mode="755",
             sha256=EXPECT[FAN_SH][1], size=EXPECT[FAN_SH][0],
             note="HDD+SoC 风扇温控引擎（只机械盘/只内置 SATA/待机不探测；含 85℃ 分级热降频）"),
        dict(action="copy", src="files/" + FAN_SVC, dst=FAN_SVC_DST, mode="644",
             sha256=EXPECT[FAN_SVC][1], size=EXPECT[FAN_SVC][0], note="oneshot 单拍执行"),
        dict(action="copy", src="files/" + FAN_TMR, dst=FAN_TMR_DST, mode="644",
             sha256=EXPECT[FAN_TMR][1], size=EXPECT[FAN_TMR][0],
             note="OnBootSec=90 / OnUnitActiveSec=5 周期调速"),
        dict(action="copy", src="files/" + CAP_G, dst=CAP_G_DST, mode="755",
             sha256=EXPECT[CAP_G][1], size=EXPECT[CAP_G][0],
             note="热降频 fail-safe：引擎心跳陈旧 >90s 且仍被限频时把 max_freq 还回去"),
        dict(action="copy", src="files/" + CAP_GSVC, dst=CAP_GSVC_DST, mode="644",
             sha256=EXPECT[CAP_GSVC][1], size=EXPECT[CAP_GSVC][0], note="oneshot 单拍执行"),
        dict(action="copy", src="files/" + CAP_GTMR, dst=CAP_GTMR_DST, mode="644",
             sha256=EXPECT[CAP_GTMR][1], size=EXPECT[CAP_GTMR][0],
             note="OnBootSec=60 / OnUnitActiveSec=30 巡检兜底"),
        dict(action="enable", unit=UNIT, target="multi-user.target", note="开机自启"),
        dict(action="enable", unit=TMR_UNIT, target="timers.target", note="温控周期表自启"),
        dict(action="enable", unit=CAP_GTMR, target="timers.target", note="热降频兜底巡检自启"),
    ]
    return {
        "name": "s2-base-pkg",
        "ver": VER,
        "lib": LIB,
        "zip": ZIP_NAME,
        "generated_by": "build_base_pkg.py",
        "policy": {
            "fnEnv": "setkey-only：禁止整文件覆盖，kernelfile 随 OTA 变化",
            "restore": "恢复逻辑复用库内安装器 --apply，不另写第二套代码",
        },
        "files": rows,
        "audit": ["files/" + FNENV_REF + "（仅留档比对，永不参与部署）"],
    }


def build_zip(mf):
    bio = io.BytesIO()
    with zipfile.ZipFile(bio, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as z:
        def put(name, data):
            zi = zipfile.ZipInfo(name, MTIME)
            zi.external_attr = 0o644 << 16
            zi.compress_type = zipfile.ZIP_DEFLATED
            z.writestr(zi, data)
        put("manifest.json", json.dumps(mf, ensure_ascii=False, indent=2).encode("utf-8"))
        for name in (DTB, BOARD, RTC, SCSI, FAN_SH, FAN_SVC, FAN_TMR, FNENV_REF,
                     CAP_G, CAP_GSVC, CAP_GTMR):
            put("files/" + name, open(os.path.join(SRC, name), "rb").read())
        put("README.txt", (
            "s2-base-pkg 基础包 %s —— 参考库\n"
            "\n"
            "本 zip 是唯一真源。安装器只会从它提取文件并落地：\n"
            "  %s  ← files/%s\n"
            "  %s  ← files/%s\n"
            "  %s  ← files/%s\n"
            "  %s  ← files/%s\n"
            "  %s  ← 只改 fdtfile= 一行（files/%s 仅留档，禁止覆盖）\n"
            "\n"
            "为什么 fnEnv 不能覆盖：里面有 kernelfile=vmlinuz-6.18.18.c1276-trim，\n"
            "OTA 换内核后这条会变；整文件 cp 会让机器按旧文件名找内核，直接起不来。\n"
            % (VER, DTB_DST, DTB, BOARD_DST, BOARD, RTC_DST, RTC, SCSI_DST, SCSI,
               FNENV_DST, FNENV_REF)
        ).encode("utf-8"))
    return bio.getvalue()


# ------------------------------------------------------------------ .run 头部
HEAD = r'''#!/bin/sh
#S2PKG:type=s2-base-pkg ver=@VER@
# =============================================================================
# s2-base-pkg 基础包 @VER@ —— 参考库落地 + 只读自检（不含自愈，自愈由 A/B/C 包负责）
#
# 参考库：@LIB@/@ZIPNAME@   （唯一真源，444）
#   files/@DTB@        @DTB_SIZE@ B  sha256 @DTB_SHA@
#   files/@BOARD@      @BOARD_SIZE@ B  sha256 @BOARD_SHA@
#   files/@RTC@        @RTC_SIZE@ B  sha256 @RTC_SHA@
#   files/@SCSI@       @SCSI_SIZE@ B  sha256 @SCSI_SHA@
#   files/@FNENV_REF@  仅审计留档，永不参与部署
#   files/s2-thermal-cap-guard.sh/.service/.timer   85℃ 热降频 fail-safe 三件
#   manifest.json        每项 action / dst / mode / sha256
#
# fnEnv.txt 特殊：只 setkey 改 fdtfile= 一行，绝不整文件覆盖
#   （kernelfile=vmlinuz-... 随 OTA 换内核，覆盖会直接让机器起不来）
#
# 用法：
#   sudo bash @RUN_NAME@             交互菜单（脚本窗口专用：不能带参数，所以无参即进菜单）
#   sudo bash @RUN_NAME@ --status    只读自检，退出码 0=全对 1=有偏差
#   sudo bash @RUN_NAME@ --apply     非交互安装/修复
#   sudo bash @RUN_NAME@ --uninstall      已禁用：基础包不可卸载，只提示升级/回退路径
#   sudo bash @RUN_NAME@ --with-guard 已移除（1.0.1 起）：守卫职责移交自愈 A/B/C，只打印迁移提示
#   bash @RUN_NAME@ --check          只验包体，不需要 root
# =============================================================================
set -u

VER='@VER@'
LIB='@LIB@'
MIGMARK='/run/s2-heal-installing'                 # 安装窗口标记：自愈引擎看到它就让路

# 只删自己写的窗口标记（别人接管了就不动）
release_mark() {
  if [ -f "$MIGMARK" ] && [ "$(head -n 1 "$MIGMARK" 2>/dev/null)" = "$$" ]; then
    rm -f "$MIGMARK" 2>/dev/null || true
  fi
}
ZIPNAME='@ZIPNAME@'
RUNNAME='@RUN_NAME@'
ZIP_SHA256='@ZIP_SHA@'
NEED_REBOOT=0
TMPZ=''
TMPD=''
TAB="$(printf '\t')"
RTSV="${TMPDIR:-/tmp}/s2rows.$$.tsv"
# 自身路径要在最早期确定：库存 zip 已就位时 resolve_zip 会提前返回，不会再赋值
SELF="$(readlink -f "$0" 2>/dev/null || printf '%s' "$0")"

say()  { printf '%s\n' "$*"; }
ok()   { printf '✅ %s\n' "$*"; }
err()  { printf '❌ %s\n' "$*" >&2; }
warn() { printf '⚠  %s\n' "$*" >&2; }
die()  { err "$*"; exit 1; }
sha_of() { [ -f "$1" ] && sha256sum "$1" 2>/dev/null | awk '{print $1}'; }
# POSIX 下没有 ${var:0:12}，统一走这个
sh12() { printf '%s' "${1:-?}" | cut -c1-12; }
cleanup() { [ -n "$TMPZ" ] && rm -f "$TMPZ" 2>/dev/null; [ -n "$TMPD" ] && rm -rf "$TMPD" 2>/dev/null; rm -f "$RTSV" 2>/dev/null; return 0; }
trap cleanup EXIT

# ------------------------------------------------------------------ 参考库定位
# 三种来源，优先级从高到低：
#   ① 库存 zip（已装过，444 只读）
#   ② base64 尾部（窗口版 .sh：纯文本，可直接粘贴进脚本窗口）
#   ③ 二进制尾部（.run：scp 到设备后执行）
resolve_zip() {
  if [ -f "$LIB/$ZIPNAME" ]; then
    local s; s="$(sha_of "$LIB/$ZIPNAME")"
    if [ "$s" = "$ZIP_SHA256" ]; then ZIP="$LIB/$ZIPNAME"; return 0; fi
    warn "库存 zip 校验不符（$(sh12 "$s")…），改用包内 payload"
  fi
  SELF="${SELF:-$(readlink -f "$0" 2>/dev/null || printf '%s' "$0")}"
  local B
  B="$(grep -an '^#__S2_REF_B64_BELOW__$' "$SELF" 2>/dev/null | head -n1 | cut -d: -f1 || true)"
  if [ -n "$B" ]; then
    TMPZ="${TMPDIR:-/tmp}/s2ref.$$.zip"
    sed -n "$((B+1)),\$p" "$SELF" | base64 -d > "$TMPZ" 2>/dev/null || return 1
    [ "$(sha_of "$TMPZ")" = "$ZIP_SHA256" ] || return 1
    ZIP="$TMPZ"; return 0
  fi
  local L
  L="$(grep -an '^#__S2_REF_PAYLOAD_BELOW__$' "$SELF" | head -n1 | cut -d: -f1 || true)"
  [ -n "$L" ] || return 1
  TMPZ="${TMPDIR:-/tmp}/s2ref.$$.zip"
  tail -n +$((L+1)) "$SELF" > "$TMPZ" || return 1
  [ "$(sha_of "$TMPZ")" = "$ZIP_SHA256" ] || return 1
  ZIP="$TMPZ"; return 0
}

# ------------------------------------------------------------------ 包体自验
if [ "${1:-}" = '--check' ]; then
  resolve_zip || { err '包体不可用：截断，或 zip 校验失败'; exit 1; }
  ok "包体完整（ver=$VER，zip $(wc -c < "$ZIP") B，$(sh12 "$ZIP_SHA256")…）"
  unzip -l "$ZIP" | sed 's/^/   /'
  exit 0
fi

# ------------------------------------------------------------------ 提权
if [ "$(id -u)" != 0 ]; then
  if [ -t 0 ] && [ -t 1 ]; then
    say "需要 root，用 sudo 重新执行…"
    exec sudo sh "$0" "$@"
  fi
  err '非交互环境（脚本窗口）无法提权：请以 root 运行，或在终端里 sudo bash 本文件'
  exit 1
fi

# 取 manifest 里的一项：8 列 TSV
mf_rows() {
  python3 - "$1" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
for f in d["files"]:
    print("\t".join([
        f.get("action", "-"), f.get("src", "-"), f.get("dst", "-"),
        f.get("mode", "-"), f.get("sha256", "-"), f.get("key", "-"),
        f.get("value", "-"), f.get("unit", "-"),
    ]))
PY
}

# 解到 $LIB/active（安装用）或临时目录（自检只读用）
prepare() {
  local mode="$1"
  resolve_zip || die '参考库与包内 payload 均不可用'
  if [ "$mode" = 'lib' ]; then
    mkdir -p "$LIB" || die "无法创建 $LIB"
    rm -rf "$LIB/active.tmp"; mkdir -p "$LIB/active.tmp" || die '无法建 active.tmp'
    unzip -qq -o "$ZIP" -d "$LIB/active.tmp" || die '解压参考库失败'
    rm -rf "$LIB/active"; mv "$LIB/active.tmp" "$LIB/active" || die '切换 active 失败'
    ACTIVE="$LIB/active"
  else
    TMPD="${TMPDIR:-/tmp}/s2refro.$$"; mkdir -p "$TMPD" || die '无法建临时目录'
    unzip -qq -o "$ZIP" -d "$TMPD" || die '解压参考库失败'
    ACTIVE="$TMPD"
  fi
  [ -f "$ACTIVE/manifest.json" ] || die '参考库缺 manifest.json'
  MF="$ACTIVE/manifest.json"
}

unlock_file() {
  local p="$1" a
  [ -f "$p" ] || return 0
  command -v lsattr >/dev/null 2>&1 || return 0
  a="$(lsattr -d "$p" 2>/dev/null | awk '{print $1}')"
  case "$a" in
    *i*) chattr -i "$p" 2>/dev/null && say "   解钉 $p" || warn "$p 解不开 immutable" ;;
  esac
}

# ------------------------------------------------------------------ 自检（只读）
show_status() {
  prepare ro
  local rows bad=0 n=0 act src dst mode sha key val unit cur
  rows="$(mf_rows "$MF")" || die '读取 manifest 失败'
  printf '%s\n' "$rows" > "$RTSV" || die '写临时行表失败'
  while IFS="$TAB" read -r act src dst mode sha key val unit; do
    [ -n "${act:-}" ] || continue
    n=$((n+1))
    case "$act" in
      copy)
        if [ ! -f "$dst" ]; then
          err "$dst 缺失（期望 $mode $(sh12 "$sha")…）"; bad=$((bad+1))
        elif [ "$(sha_of "$dst")" = "$sha" ]; then
          ok "$dst  $(sh12 "$sha")… 一致"
        else
          err "$dst 内容不符：$(sha_of "$dst" | cut -c1-12)… ≠ $(sh12 "$sha")…"; bad=$((bad+1))
        fi ;;
      setkey)
        cur="$(grep -m1 "^$key=" "$dst" 2>/dev/null | cut -d= -f2-)"
        if [ "$cur" = "$val" ]; then
          ok "$dst  $key=$val"
        else
          err "$dst  $key=${cur:-<行缺失>}（应为 $val）"; bad=$((bad+1))
        fi ;;
      enable)
        if systemctl is-enabled "$unit" >/dev/null 2>&1; then
          ok "$unit 已 enable"
        else
          err "$unit 未 enable"; bad=$((bad+1))
        fi ;;
    esac
  done < "$RTSV"
  say ''
  if [ "$bad" = 0 ]; then ok "自检通过：$n 项全部一致"; return 0; fi
  err "自检发现 $bad 处偏差（共 $n 项）"; return 1
}

# ------------------------------------------------------------------ 旧库归档
# 换代（如 1.0.0 纯净库 → s2-ref-base-1.0.0）时，同目录里别的 zip/run 一律移到
# $LIB/archive/oldlib-<ts>/，只搬不删：新库成为库内唯一真源，旧库仍可人工回捞。
archive_old_lib() {
  local f ts d moved=0
  ts="$(date +%Y%m%d-%H%M%S)"; d="$LIB/archive/oldlib-$ts"
  for f in "$LIB"/*.zip "$LIB"/*.run; do
    [ -f "$f" ] || continue
    case "$(basename "$f")" in
      "$ZIPNAME"|"$RUNNAME") continue ;;
    esac
    mkdir -p "$d" 2>/dev/null || { warn "无法建归档目录 $d"; return 0; }
    if mv -f "$f" "$d/" 2>/dev/null; then
      ok "旧库已归档 $(basename "$f") → $d"; moved=$((moved+1))
    else
      warn "归档 $(basename "$f") 失败（继续安装）"
    fi
  done
  if [ "$moved" != 0 ]; then
    say "   注意：库内真源已换成 $(basename "$ZIPNAME")。若机上仍留着 1.0.0 的守卫单元，它会指向旧安装器，按下面的迁移提示撤掉即可。"
  fi
  return 0
}

# ------------------------------------------------------------------ 安装 / 修复
do_apply() {
  prepare lib
  local rows act src dst mode sha key val unit cur ts bkd changed=0
  # 安装窗口：自愈引擎看到这个标记就让路，避免和本安装器并发写同一批落点。
  # 标记里写本进程 pid（自愈 2.0.2 起会先探 pid 是否还活着），
  # 被 kill -9 抓不到 trap 时也不会让引擎白等——属主一消失标记即视为陈旧。
  printf '%s\n' "$$" > "$MIGMARK" 2>/dev/null || true
  trap 'release_mark' EXIT INT TERM HUP
  ts="$(date +%Y%m%d-%H%M%S)"; bkd="$LIB/backup/$ts"
  mkdir -p "$bkd" || die '无法建备份目录'
  # /boot 真要写才临时重挂 rw；判据必须整项匹配 —— fstab 里 errors=remount-ro
  # 本身就含 'ro'，用 grep -q 'ro' 会天天误判。写完不回挂只读：fnOS 的 fstab
  # 本来就是 rw，OTA 装内核/换 dtb 都要写 /boot。
  if findmnt -no OPTIONS /boot 2>/dev/null | tr ',' '\n' | grep -qx 'ro'; then
    mount -o remount,rw /boot >/dev/null 2>&1 || warn '/boot remount rw 失败'
  fi
  archive_old_lib
  # 参考库归档
  if [ "$(sha_of "$LIB/$ZIPNAME")" != "$ZIP_SHA256" ]; then
    cp -f "$ZIP" "$LIB/$ZIPNAME.tmp" && chmod 444 "$LIB/$ZIPNAME.tmp" \
      && mv -f "$LIB/$ZIPNAME.tmp" "$LIB/$ZIPNAME" && ok "参考库已就位 $LIB/$ZIPNAME" \
      || warn '参考库归档失败'
  else
    say "= 参考库已在位 $LIB/$ZIPNAME"
  fi
  if [ ! -f "$LIB/$RUNNAME" ] || [ "$(sha_of "$LIB/$RUNNAME")" != "$(sha_of "$SELF")" ]; then
    cp -f "$SELF" "$LIB/$RUNNAME.tmp" && chmod 644 "$LIB/$RUNNAME.tmp" \
      && mv -f "$LIB/$RUNNAME.tmp" "$LIB/$RUNNAME" && ok "安装器已存入库 $LIB/$RUNNAME" \
      || warn '安装器归档失败（自愈包依赖它，务必重跑一次）'
  fi
  rows="$(mf_rows "$MF")" || die '读取 manifest 失败'
  printf '%s\n' "$rows" > "$RTSV" || die '写临时行表失败'
  while IFS="$TAB" read -r act src dst mode sha key val unit; do
    [ -n "${act:-}" ] || continue
    case "$act" in
      copy)
        if [ -f "$dst" ] && [ "$(sha_of "$dst")" = "$sha" ]; then
          say "= $dst 已一致，跳过"; continue
        fi
        if [ -f "$dst" ]; then
          cp -a "$dst" "$bkd/$(basename "$dst").orig" 2>/dev/null || warn "备份 $dst 失败"
        fi
        mkdir -p "$(dirname "$dst")" 2>/dev/null
        unlock_file "$dst"
        rm -f "$dst.new"
        if cp -f "$ACTIVE/$src" "$dst.new" && chmod "$mode" "$dst.new" \
           && chown root:root "$dst.new" && mv -f "$dst.new" "$dst"; then
          sync; ok "写入 $dst"; changed=$((changed+1))
          case "$dst" in /boot/*) NEED_REBOOT=1 ;; esac
        else
          rm -f "$dst.new"; err "写 $dst 失败"; continue
        fi ;;
      setkey)
        cur="$(grep -m1 "^$key=" "$dst" 2>/dev/null | cut -d= -f2-)"
        if [ "$cur" = "$val" ]; then say "= $dst 的 $key 已正确，跳过"; continue; fi
        if [ ! -f "$dst" ]; then
          err "$dst 不存在：fnEnv 不由本包创建，拒绝凭空生成"; continue
        fi
        cp -a "$dst" "$bkd/$(basename "$dst").orig" 2>/dev/null || warn "备份 $dst 失败"
        unlock_file "$dst"
        [ -f "$dst.ours" ] || cp -a "$dst" "$dst.ours" 2>/dev/null || true
        if grep -q "^$key=" "$dst"; then
          sed -i "s|^$key=.*|$key=$val|" "$dst"
        else
          printf '\n%s=%s\n' "$key" "$val" >> "$dst"
        fi
        if [ "$(grep -m1 "^$key=" "$dst" 2>/dev/null | cut -d= -f2-)" = "$val" ]; then
          sync; ok "改 $dst 的 $key=$val（其余行原样保留）"
          changed=$((changed+1)); NEED_REBOOT=1
        else
          err "改 $dst 的 $key 未生效（只读/immutable？）"
        fi ;;
      enable)
        # 必须先判再动：无条件 enable 会平白多一次无意义写入
        if systemctl is-enabled "$unit" >/dev/null 2>&1; then
          say "= $unit 已 enable，跳过"
        else
          systemctl daemon-reload >/dev/null 2>&1 || true
          if systemctl enable "$unit" >/dev/null 2>&1; then
            ok "已 enable $unit"; changed=$((changed+1))
          else
            err "enable $unit 失败"
          fi
        fi ;;
    esac
  done < "$RTSV"
  say ''
  if [ "$changed" = 0 ]; then ok '没有任何改动：系统已与参考库一致'; else ok "共落地 $changed 处改动"; fi
  # 自愈/守卫调用本函数很频繁：没写任何东西就别留空备份目录
  if [ -d "$bkd" ] && [ -z "$(ls -A "$bkd" 2>/dev/null)" ]; then rmdir "$bkd" 2>/dev/null; fi
  [ -d "$bkd" ] && say "备份目录：$bkd"
  if [ "$NEED_REBOOT" = 1 ]; then
    say ''
    warn 'DTB / fnEnv 已写入，需重启才生效（本包不会自动重启）'
    say '   手动执行：sudo reboot'
  fi
  guard_notice
  release_mark
  return 0
}

# ------------------------------------------------------------------ 旧守卫迁移提示（1.0.1 起不再提供守卫）
# 守卫（s2-ref-guard.service + s2-ref-restore.sh）与自愈 B 模式完全同构：
#   同一对 target（multi-user + shutdown）、同一份库内 .run --apply。
# 因此 1.0.1 不再安装它；已经装过守卫的机器由自愈 A/B/C 接管，下面只做只读提示，
# 不自动删任何东西（避免替用户决定撤除系统单元）。
guard_notice() {
  [ -f /etc/systemd/system/s2-ref-guard.service ] || return 0
  say ''
  warn '检测到 1.0.0 时期的一致性守卫仍在机上：'
  say '   /etc/systemd/system/s2-ref-guard.service'
  say '   /usr/local/sbin/s2-ref-restore.sh（第 5 行 RUN= 指向库内旧安装器）'
  say '  守卫与自愈 B/C 同构，装过自愈后它会和自愈重复触发（幂等无错，但多一次写入）。'
  say '  需要撤除时手工执行（本包不会代删）：'
  say '     systemctl disable --now s2-ref-guard.service'
  say '     rm -f /etc/systemd/system/s2-ref-guard.service /usr/local/sbin/s2-ref-restore.sh'
  say '     systemctl daemon-reload'
}

# ------------------------------------------------------------------ 基础包不可卸载
# 基础包是各档自愈的公共底层，一经部署只允许两条路：
#   升级 = 装更高版本的 s2-base-pkg；回退 = 装 archive/oldlib-* 里的旧库安装器。
# 不提供删除：半移除最容易把下次启动打坏，而 dtb / fnEnv 又是启动面。
do_uninstall() {
  say ''
  err '基础包一经部署不提供卸载。'
  say ''
  say '允许的两条路：'
  say '  升级：装更高版本的 s2-base-pkg-<ver>.run（幂等，只写有差异的项）'
  say '  回退：装 $LIB/archive/oldlib-* 里的旧库安装器'
  say ''
  say '本包不会自动删任何东西。确需彻底移除请人工处理（顺序无关）：'
  say '  /boot/dtb/rockchip/<dtb>'
  say '  /boot/board.json'
  say '  /boot/fnEnv.txt 里的 fdtfile= 一行'
  say '  /etc/modules-load.d/s2-rtc-first.conf'
  say '  /etc/systemd/system/scsi-rescan.service（含 systemctl disable）'
  return 1
}

show_archive() {
  local d any=0
  say ''
  say "旧库归档：$LIB/archive"
  for d in "$LIB"/archive/oldlib-*; do
    [ -d "$d" ] || continue
    any=1
    say "  $(basename "$d")"
    ls -1 "$d" 2>/dev/null | sed 's/^/    /'
  done
  [ "$any" = 1 ] && return 0
  say '  （空：本机还没有换过库）'
}

# ------------------------------------------------------------------ 参考库查看
show_lib() {
  prepare ro
  say "参考库 $ZIPNAME"
  say "  zip  sha256 ${ZIP_SHA256}"
  unzip -l "$ZIP" | sed 's/^/  /'
  say ''
  if [ -f "$LIB/$ZIPNAME" ]; then
    say "库存副本：$LIB/$ZIPNAME  $(sha_of "$LIB/$ZIPNAME")"
  else
    say "库存副本：尚未安装（首次安装时写入）"
  fi
  show_archive
}

# ------------------------------------------------------------------ 菜单
menu() {
  cat <<EOF2
──────────────────────────────────────────────────────────────
 s2-base-pkg 基础包 $VER        参考库：$LIB
──────────────────────────────────────────────────────────────
   1) 安装 / 修复 / 升级   落地 5 个对象（幂等：先比对，有差异才写）
   2) 自检               只读比对，不改任何文件
   3) 查看参考库与旧库      zip 清单、sha256、archive 内旧库
   0) 退出               结束

 基础包不可卸载：换档只有两条路 —— 装更高版本(升级)，或装回 archive 里的旧库(回退)。
EOF2
}

# 交互读取统一走 /dev/tty：脚本窗口里 stdin 往往不是终端（甚至被脚本正文占用）
HAVE_TTY=0
# 注意：`:` 是特殊内建，重定向失败会直接杀掉 dash 整个脚本，必须放在子 shell 里探
if ( : < /dev/tty ) 2>/dev/null; then HAVE_TTY=1; fi

rdin() {   # 读一行到 RDLINE，成功返回 0
  if [ "$HAVE_TTY" = 1 ]; then IFS= read -r RDLINE </dev/tty; else IFS= read -r RDLINE; fi
}

after_action() {
  printf '\n输入 m 返回菜单，0 结束：'
  if rdin; then
    case "${RDLINE:-}" in
      0|q|Q) say '结束'; exit 0 ;;
      *) : ;;            # m 或其它任何输入，一律回菜单
    esac
  else
    say ''
    say '（无可用交互输入，结束）'
    exit 0
  fi
}

interactive() {
  while :; do
    say ''
    menu
    printf '选择 [1/2/3/0]（m 重绘菜单，0 结束）: '
    if ! rdin; then
      say ''
      say "无可用交互输入（/dev/tty 打不开且 stdin 已结束）。"
      say "如需非交互执行：--check（只校验包体）/ --apply（直接安装）/ --status（只读自检）"
      exit 0
    fi
    ans=${RDLINE:-}
    case "$ans" in
      1) do_apply; after_action ;;
      2) show_status; after_action ;;
      3) show_lib; after_action ;;
      m|M|'') : ;;
      0|q|Q) say '结束'; exit 0 ;;
      *) warn "无效选择：${ans}" ;;
    esac
  done
}

# ------------------------------------------------------------------ 入口
case "${1:-}" in
  '')
    # 无参数一律进菜单：脚本窗口不能传参，只能靠交互选动作
    interactive ;;
  --menu) interactive ;;
  --status) show_status; exit $? ;;
  --apply) do_apply; exit $? ;;
  --uninstall) do_uninstall; exit $? ;;
  --with-guard) say '1.0.1 起不再提供一致性守卫：职责已移交自愈 A/B/C（同构：multi-user + shutdown 各一次）。'; guard_notice; exit 2 ;;
  --lib) show_lib; exit $? ;;
  -h|--help) sed -n '3,26p' "$0"; exit 0 ;;
  *) err "未知参数：$1"; exit 2 ;;
esac
exit 0
# 下一行由构建器追加：payload 分界标记，其后为 zip 二进制
'''


def render_head(zip_sha):
    sizes = {k: v[0] for k, v in EXPECT.items()}
    shas = {k: v[1] for k, v in EXPECT.items()}
    out = HEAD
    for k, v in (
        ("@VER@", VER), ("@LIB@", LIB), ("@ZIPNAME@", ZIP_NAME),
        ("@RUN_NAME@", RUN_NAME), ("@ZIP_SHA@", zip_sha),
        ("@DTB@", DTB), ("@DTB_SIZE@", str(sizes[DTB])), ("@DTB_SHA@", shas[DTB]),
        ("@BOARD@", BOARD), ("@BOARD_SIZE@", str(sizes[BOARD])), ("@BOARD_SHA@", shas[BOARD]),
        ("@RTC@", RTC), ("@RTC_SIZE@", str(sizes[RTC])), ("@RTC_SHA@", shas[RTC]),
        ("@SCSI@", SCSI), ("@SCSI_SIZE@", str(sizes[SCSI])), ("@SCSI_SHA@", shas[SCSI]),
        ("@FNENV_REF@", FNENV_REF),
    ):
        out = out.replace(k, v)
    return out


def verify_run(path, zip_sha):
    data = open(path, "rb").read()
    needle = ("\n" + MARKER + "\n").encode()
    idx = data.rfind(needle)
    if idx < 0:
        die("找不到独占一行的 payload 标记")
    payload = data[idx + len(needle):]
    if hashlib.sha256(payload).hexdigest() != zip_sha:
        die("payload sha256 与头部声明不符")
    got = {}
    with zipfile.ZipFile(io.BytesIO(payload)) as z:
        names = z.namelist()
        for n in names:
            if n.startswith("files/"):
                got[n[6:]] = hashlib.sha256(z.read(n)).hexdigest()
        mfj = json.loads(z.read("manifest.json"))
    errs = []
    for name, (size, sha) in EXPECT.items():
        if got.get(name) != sha:
            errs.append("zip 内 %s sha256 不符" % name)
    if len(mfj.get("files", [])) != 14:
        errs.append("manifest 项数不是 14")
    return payload, names, mfj, errs


# ============================================================ 离线镜像包 .run
IMG_RUN_NAME = "s2-base-pkg-img-%s.run" % VER
IMG_MARKER = "#__S2_PAYLOAD_BELOW__"      # gen-image.sh 认的标记，与自解压包不同
IMG_MTIME = 1733590000

WIN_RUN_NAME = "s2-base-pkg-%s-窗口版.sh" % VER
B64_MARKER = "#__S2_REF_B64_BELOW__"      # 窗口版：其后全是 base64，纯文本可粘贴


def image_manifest():
    """gen-image.sh 的 install.manifest：TAB 分列，src 不带 files/，boot 不带 /boot。"""
    rows = [
        ("boot", "/dtb/rockchip/" + DTB, DTB, "644", "r3 定制 DTB（thermal 62/70/75/80 四阶 + passive85 + crit95、hw-tshut105、风扇 30%~100%）"),
        ("boot", "/board.json", BOARD, "644", "主板描述（wocyber 口径，只留 model + 空 led）"),
        ("root", RTC_DST, RTC, "644", "modules-load 抢先加载 rtc_hym8563，退出 udev 竞态"),
        ("root", SCSI_DST, SCSI, "644", "开机扫 SCSI 总线（独立 unit）"),
        ("root", FAN_SH_DST, FAN_SH, "755", "HDD+SoC 风扇温控引擎（含 85℃ 分级热降频）"),
        ("root", FAN_SVC_DST, FAN_SVC, "644", "温控 oneshot 单拍执行"),
        ("root", FAN_TMR_DST, FAN_TMR, "644", "温控周期表 OnBootSec=90 / OnUnitActiveSec=5"),
        ("root", CAP_G_DST, CAP_G, "755", "热降频 fail-safe 巡检脚本"),
        ("root", CAP_GSVC_DST, CAP_GSVC, "644", "热降频兜底 oneshot"),
        ("root", CAP_GTMR_DST, CAP_GTMR, "644", "热降频兜底 OnBootSec=60 / OnUnitActiveSec=30"),
        ("enable", "multi-user.target", UNIT, "", "开机自启"),
        ("enable", "timers.target", TMR_UNIT, "", "温控周期表自启"),
        ("enable", "timers.target", CAP_GTMR, "", "热降频兜底巡检自启"),
        ("fnenv", "fdtfile=" + FDTFILE_VALUE, "", "", "只改这一行：kernelfile/extraargs/console 保持镜像原值"),
    ]
    head = "# gen-image.sh 专用清单：TAB 分列，勿用空格对齐\n"
    return head + "".join(
        "\t".join([k, f2, f3, f4, note]).rstrip("\t") + "\n"
        for k, f2, f3, f4, note in rows)


def image_manifest_selfcheck(text):
    """按 gen-image.sh 的规则预检，避免到 Linux 侧才发现被拒。"""
    errs = []
    for i, raw in enumerate(text.splitlines(), 1):
        if not raw or raw.startswith("#"):
            continue
        f = raw.split("\t")
        k = f[0]
        if k not in ("root", "boot", "enable", "fnenv"):
            errs.append("行%d kind 非法：%s" % (i, k))
            continue
        if k in ("root", "boot"):
            if len(f) < 3 or not f[1] or not f[2]:
                errs.append("行%d %s 缺目标或源" % (i, k))
                continue
            if not f[1].startswith("/"):
                errs.append("行%d 目标非绝对路径" % i)
            if f[1] == "/boot" or f[1].startswith("/boot/"):
                errs.append("行%d 带了 /boot 前缀" % i)
            if f[2].startswith("files/"):
                errs.append("行%d src 带了 files/ 前缀" % i)
            if k == "root" and not f[1].startswith("/etc/systemd/system/" + UNIT) \
               and f[1] != RTC_DST and f[1] != SCSI_DST \
               and f[1] not in (FAN_SH_DST, FAN_SVC_DST, FAN_TMR_DST,
                                CAP_G_DST, CAP_GSVC_DST, CAP_GTMR_DST):
                errs.append("行%d root 落点可疑：%s" % (i, f[1]))
        if k == "fnenv" and "=" not in f[1]:
            errs.append("行%d fnenv 不是 key=value" % i)
    return errs


def build_image_payload():
    man = image_manifest()
    errs = image_manifest_selfcheck(man)
    if errs:
        die("镜像包清单预检不通过：\n  " + "\n  ".join(errs))
    raw = io.BytesIO()
    with tarfile.open(fileobj=raw, mode="w", format=tarfile.GNU_FORMAT) as tf:
        def put(name, data, mode=0o644):
            ti = tarfile.TarInfo(name)
            ti.size, ti.mode, ti.mtime = len(data), mode, IMG_MTIME
            ti.uid = ti.gid = 0
            ti.uname = ti.gname = "root"
            tf.addfile(ti, io.BytesIO(data))
        put("install.manifest", man.encode("utf-8"))
        for name in (DTB, BOARD, RTC, SCSI, FAN_SH, FAN_SVC, FAN_TMR,
                     CAP_G, CAP_GSVC, CAP_GTMR):
            put("files/" + name, open(os.path.join(SRC, name), "rb").read())
    gz = io.BytesIO()
    with __import__("gzip").GzipFile(fileobj=gz, mode="wb", compresslevel=9, mtime=0) as g:
        g.write(raw.getvalue())
    return gz.getvalue(), man


IMG_HEAD = r'''#!/usr/bin/env bash
#S2PKG:type=image ver=@VER@
# =============================================================================
# s2-base-pkg 镜像包 @VER@ —— 只供 gen-image.sh 离线嵌入，不在机型上安装
#
# 装什么（由包内 install.manifest 决定）：
#   /boot/dtb/rockchip/@DTB@   @DTB_SIZE@ B  @DTB_SHA@
#   /boot/board.json            @BOARD_SIZE@ B  @BOARD_SHA@
#   /etc/modules-load.d/@RTC@   @RTC_SIZE@ B  @RTC_SHA@
#   /etc/systemd/system/@SCSI@  @SCSI_SIZE@ B  @SCSI_SHA@
#   /usr/local/sbin/@FAN@       @FAN_SIZE@ B  @FAN_SHA@   （HDD+SoC 温控引擎，755）
#   /etc/systemd/system/@FANSVC@ @FANSVC_SIZE@ B  @FANSVC_SHA@
#   /etc/systemd/system/@FANTMR@ @FANTMR_SIZE@ B  @FANTMR_SHA@
#   并 enable @FANTMR@ → timers.target
#   /usr/local/sbin/@CAPG@       @CAPG_SIZE@ B  @CAPG_SHA@   （热降频 fail-safe，755）
#   /etc/systemd/system/@CAPGSVC@ @CAPGSVC_SIZE@ B  @CAPGSVC_SHA@
#   /etc/systemd/system/@CAPGTMR@ @CAPGTMR_SIZE@ B  @CAPGTMR_SHA@
#   并 enable @CAPGTMR@ → timers.target
#   注意：/etc/s2-fan-hdd.conf 不进包 —— 引擎内建默认曲线、只 source 不生成，
#         用户手调后不会被自愈回写覆盖。
#   改 /boot/fnEnv.txt：fdtfile=@FDTFILE@（只这一行）
#
# 不含：参考库、一致性守卫单元、任何自愈单元。本包没有 apply.sh。
#
# 用法（Linux 主机）：
#   sudo bash gen-image.sh <底图.img> "@RUN_NAME@" -o <输出.img>
#   bash "@RUN_NAME@" --check        # 只验包体，不需要 root
# =============================================================================
set -uo pipefail
PAYLOAD_SHA256='@PAYLOAD_SHA@'
MARKER=$'\x23__S2_PAYLOAD_BELOW__'

if [ "${1:-}" = "--check" ]; then
  SELF="$(readlink -f "$0" 2>/dev/null || printf '%s' "$0")"
  L="$(grep -an "^${MARKER}$" "$SELF" | head -n1 | cut -d: -f1 || true)"
  [ -n "$L" ] || { echo "❌ 找不到 payload 分界标记，文件被截断"; exit 1; }
  T="${TMPDIR:-/tmp}/s2img.$$.tgz"
  tail -n +$((L+1)) "$SELF" > "$T"
  A="$(sha256sum "$T" | awk '{print $1}')"
  if [ "$A" = "$PAYLOAD_SHA256" ]; then
    echo "✅ 包体完整（ver=@VER@，payload ${PAYLOAD_SHA256:0:16}…，$(wc -c < "$T") B）"
    tar -tzf "$T" | sed 's/^/   /'
    rm -f "$T"; exit 0
  fi
  echo "❌ payload 校验失败：实际 $A / 期望 $PAYLOAD_SHA256"; rm -f "$T"; exit 1
fi

echo "本包仅用于离线嵌入镜像，不在机型上安装。"
echo "  sudo bash gen-image.sh <底图.img> \"$0\" -o <输出.img>"
exit 2
# 下一行由构建器追加：payload 分界标记，其后为 tar.gz
'''


def render_img_head(payload_sha):
    sizes = {k: v[0] for k, v in EXPECT.items()}
    shas = {k: v[1] for k, v in EXPECT.items()}
    out = IMG_HEAD
    for k, v in (
        ("@VER@", VER), ("@RUN_NAME@", IMG_RUN_NAME), ("@PAYLOAD_SHA@", payload_sha),
        ("@DTB@", DTB), ("@DTB_SIZE@", str(sizes[DTB])), ("@DTB_SHA@", shas[DTB]),
        ("@BOARD@", BOARD), ("@BOARD_SIZE@", str(sizes[BOARD])), ("@BOARD_SHA@", shas[BOARD]),
        ("@RTC@", RTC), ("@RTC_SIZE@", str(sizes[RTC])), ("@RTC_SHA@", shas[RTC]),
        ("@SCSI@", SCSI), ("@SCSI_SIZE@", str(sizes[SCSI])), ("@SCSI_SHA@", shas[SCSI]),
        ("@FAN@", FAN_SH), ("@FAN_SIZE@", str(sizes[FAN_SH])), ("@FAN_SHA@", shas[FAN_SH]),
        ("@FANSVC@", FAN_SVC), ("@FANSVC_SIZE@", str(sizes[FAN_SVC])),
        ("@FANSVC_SHA@", shas[FAN_SVC]),
        ("@FANTMR@", FAN_TMR), ("@FANTMR_SIZE@", str(sizes[FAN_TMR])),
        ("@FANTMR_SHA@", shas[FAN_TMR]),
        ("@CAPG@", CAP_G), ("@CAPG_SIZE@", str(sizes[CAP_G])), ("@CAPG_SHA@", shas[CAP_G]),
        ("@CAPGSVC@", CAP_GSVC), ("@CAPGSVC_SIZE@", str(sizes[CAP_GSVC])),
        ("@CAPGSVC_SHA@", shas[CAP_GSVC]),
        ("@CAPGTMR@", CAP_GTMR), ("@CAPGTMR_SIZE@", str(sizes[CAP_GTMR])),
        ("@CAPGTMR_SHA@", shas[CAP_GTMR]),
        ("@FDTFILE@", FDTFILE_VALUE),
    ):
        out = out.replace(k, v)
    return out


def verify_img_run(path, payload_sha):
    data = open(path, "rb").read()
    needle = ("\n" + IMG_MARKER + "\n").encode()
    if data.count(needle) != 1:
        die("镜像包 marker 出现 %d 次（必须恰好 1 次）" % data.count(needle))
    idx = data.index(needle)
    payload = data[idx + len(needle):]
    if hashlib.sha256(payload).hexdigest() != payload_sha:
        die("镜像包 payload sha256 不符")
    errs = []
    with tarfile.open(fileobj=io.BytesIO(payload), mode="r:gz") as tf:
        names = tf.getnames()
        if "install.manifest" not in names:
            errs.append("payload 根目录没有 install.manifest")
        for n in names:
            if n.startswith("files/") and n[6:] in EXPECT:
                data_in = tf.extractfile(n).read()
                if hashlib.sha256(data_in).hexdigest() != EXPECT[n[6:]][1]:
                    errs.append("%s 内容不符" % n)
        man = tf.extractfile("install.manifest").read().decode("utf-8")
    errs += image_manifest_selfcheck(man)
    return payload, names, man, errs


def main():
    if "--check" in sys.argv:
        p = os.path.join(OUT, RUN_NAME)
        data = open(p, "rb").read()
        needle = ("\n" + MARKER + "\n").encode()
        idx = data.rfind(needle)
        payload = data[idx + len(needle):]
        say("✅ payload %d B  sha256 %s…" % (len(payload), hashlib.sha256(payload).hexdigest()[:16]))
        with zipfile.ZipFile(io.BytesIO(payload)) as z:
            say("   内含：%s" % ", ".join(z.namelist()))
        return 0

    say("=== 1. 真源指纹闸 ===")
    errs = check_sources()
    if errs:
        die("源文件不合格：\n  " + "\n  ".join(errs))
    for name, (size, sha) in EXPECT.items():
        say("  %-28s %6d B  %s…" % (name, size, sha[:16]))
    say("  %-28s 仅审计留档" % FNENV_REF)

    say("\n=== 2. 组装参考库 zip ===")
    mf = manifest()
    zbytes = build_zip(mf)
    zsha = hashlib.sha256(zbytes).hexdigest()
    say("  %s  %d B  sha256 %s…" % (ZIP_NAME, len(zbytes), zsha[:16]))

    say("\n=== 3. 生成交互式 .run ===")
    os.makedirs(OUT, exist_ok=True)
    head = render_head(zsha).encode("utf-8")
    blob = head + MARKER.encode() + b"\n" + zbytes
    runp = os.path.join(OUT, RUN_NAME)
    open(runp, "wb").write(blob)
    zip_out = os.path.join(OUT, ZIP_NAME)
    open(zip_out, "wb").write(zbytes)
    say("  %s  %d B" % (runp, len(blob)))
    say("  %s  %d B" % (zip_out, len(zbytes)))

    say("\n=== 3c. 生成窗口版 .sh（纯文本 + base64，可整段粘贴进脚本窗口） ===")
    import base64 as _b64
    enc = _b64.b64encode(zbytes).decode("ascii")
    wrapped = "\n".join(enc[i:i + 76] for i in range(0, len(enc), 76))
    wblob = (render_head(zsha) + B64_MARKER + "\n" + wrapped + "\n").encode("utf-8")
    winp = os.path.join(OUT, WIN_RUN_NAME)
    open(winp, "wb").write(wblob)
    say("  %s  %d B  （base64 %d 字符）" % (WIN_RUN_NAME, len(wblob), len(enc)))

    say("\n=== 3b. 生成离线镜像包 .run（gen-image.sh 专用） ===")
    ipayload, iman = build_image_payload()
    isha = hashlib.sha256(ipayload).hexdigest()
    ihead = render_img_head(isha).encode("utf-8")
    iblob = ihead + IMG_MARKER.encode() + b"\n" + ipayload
    imgp = os.path.join(OUT, IMG_RUN_NAME)
    open(imgp, "wb").write(iblob)
    say("  %s  %d B  payload %d B sha256 %s…" % (IMG_RUN_NAME, len(iblob), len(ipayload), isha[:16]))

    say("\n=== 4. 产物自验 ===")
    payload, names, mfj, verrs = verify_run(runp, zsha)
    if verrs:
        die("\n  ".join(verrs))
    say("  payload 回读 %d B，sha256 一致" % len(payload))
    say("  zip 内含 %d 项：%s" % (len(names), ", ".join(names)))
    say("  manifest %d 项：" % len(mfj["files"]))
    for f in mfj["files"]:
        if f["action"] == "copy":
            say("    copy   %s" % f["dst"])
        elif f["action"] == "setkey":
            say("    setkey %s  %s=%s" % (f["dst"], f["key"], f["value"]))
        else:
            say("    enable %s" % f["unit"])

    say("\n=== 4b. 镜像包自验（按 gen-image.sh 规则） ===")
    ipay, inames, iman, ierrs = verify_img_run(imgp, isha)
    if ierrs:
        die("\n  ".join(ierrs))
    say("  payload 回读 %d B，sha256 一致，marker 恰好 1 行" % len(ipay))
    say("  tar 内含：%s" % ", ".join(inames))
    say("  install.manifest：")
    for line in iman.splitlines():
        if line.startswith("#") or not line:
            continue
        say("    " + line.replace("\t", "  |  "))

    say("\n=== 4c. 窗口版自验（base64 尾部可还原同一 zip） ===")
    wdata = open(winp, "rb").read()
    wneedle = (B64_MARKER + "\n").encode()
    if wdata.count(wneedle) != 1:
        die("窗口版 B64 标记出现 %d 次（必须恰好 1 次）" % wdata.count(wneedle))
    widx = wdata.index(wneedle) + len(wneedle)
    wdec = _b64.b64decode(wdata[widx:])
    if hashlib.sha256(wdec).hexdigest() != zsha:
        die("窗口版解码后 zip sha256 不符")
    say("  解码 %d B，sha256 与 .run 的 payload 一致" % len(wdec))
    say("  纯 ASCII 检查：%s" % ("通过" if wdata.decode("ascii", "ignore") == wdata.decode("utf-8", "ignore") else "有非 ASCII 字节"))

    say("\n=== 5. 交付指纹 ===")
    say("  run  : %d B  sha256 %s" % (len(blob), hashlib.sha256(blob).hexdigest()[:32]))
    say("  zip  : %d B  sha256 %s" % (len(zbytes), zsha))
    say("  img  : %d B  sha256 %s" % (len(iblob), hashlib.sha256(iblob).hexdigest()[:32]))
    say("  win  : %d B  sha256 %s" % (len(wblob), hashlib.sha256(wblob).hexdigest()[:32]))
    return 0


if __name__ == "__main__":
    sys.exit(main())

