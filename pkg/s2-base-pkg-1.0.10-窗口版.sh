#!/bin/sh
#S2PKG:type=s2-base-pkg ver=1.0.10
# =============================================================================
# s2-base-pkg 基础包 1.0.10 —— 参考库落地 + 只读自检（不含自愈，自愈由 A/B/C 包负责）
#
# 参考库：/var/lib/s2-ref/s2-ref-base-1.0.10.zip   （唯一真源，444）
#   files/rk3568-wocyber-s2-r3.dtb        75112 B  sha256 eb88248523ea13d2713608d480764f5d5891f68dd9491f9d7c32127b8189e490
#   files/board.json      94 B  sha256 2d28a64fca119aec8f09ab577082a452c066308db48f6c762fe04f4cd8b891c9
#   files/s2-rtc-first.conf        306 B  sha256 072d55318d3a0acd2dfa82a79e00d2a837dceaa8d58de0f47dfa7635e69d2f3d
#   files/scsi-rescan.service       814 B  sha256 e194ac5baa841215b707040cd1892710c88f515aeee750dbaeb956d62c90e9a6
#   files/fnEnv.reference.txt  仅审计留档，永不参与部署
#   files/s2-thermal-cap-guard.sh/.service/.timer   85℃ 热降频 fail-safe 三件
#   manifest.json        每项 action / dst / mode / sha256
#
# fnEnv.txt 特殊：只 setkey 改 fdtfile= 一行，绝不整文件覆盖
#   （kernelfile=vmlinuz-... 随 OTA 换内核，覆盖会直接让机器起不来）
#
# 用法：
#   sudo bash s2-base-pkg-1.0.10.run             交互菜单（脚本窗口专用：不能带参数，所以无参即进菜单）
#   sudo bash s2-base-pkg-1.0.10.run --status    只读自检，退出码 0=全对 1=有偏差
#   sudo bash s2-base-pkg-1.0.10.run --apply     非交互安装/修复
#   sudo bash s2-base-pkg-1.0.10.run --uninstall      已禁用：基础包不可卸载，只提示升级/回退路径
#   sudo bash s2-base-pkg-1.0.10.run --with-guard 已移除（1.0.1 起）：守卫职责移交自愈 A/B/C，只打印迁移提示
#   bash s2-base-pkg-1.0.10.run --check          只验包体，不需要 root
# =============================================================================
set -u

VER='1.0.10'
LIB='/var/lib/s2-ref'
MIGMARK='/run/s2-heal-installing'                 # 安装窗口标记：自愈引擎看到它就让路

# 只删自己写的窗口标记（别人接管了就不动）
release_mark() {
  if [ -f "$MIGMARK" ] && [ "$(head -n 1 "$MIGMARK" 2>/dev/null)" = "$$" ]; then
    rm -f "$MIGMARK" 2>/dev/null || true
  fi
}
ZIPNAME='s2-ref-base-1.0.10.zip'
RUNNAME='s2-base-pkg-1.0.10.run'
ZIP_SHA256='60b4d7b24bc8837bfd7b8af9d7c38a067c246fb106c992631002850fc6da768c'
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
#__S2_REF_B64_BELOW__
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
n+cP7HOGDNLOrzrBlD88RyB6Oi82E87pvLBIXtB27wfS/aHECs4IeUgUJ557HIyeB/d6MDbzwsWA
OXBGGe/O0bxMzW3D3iWYx3oK/8HZJU/Lzz/9u1Wqb/drUiYy7NIIWIzLiR/s79MJ/mC3RvuYz3E7
psoh2q0rNL5PZt21W3k0r9RofpmpZUnQbrSgPzUlNmwQGsb+A4+L4UlZmrtDJpvHsAlSZkLpBtK9
JnLFeTOyzRvcC3TDhaaXfORU9qfR+vml5N3wOE9XkTHz8kXghIdkkPYb9wUjFhSrEcSHHLQxP8dS
aUcIP/48gvOdgxq9YaTnVedtlqazmSnnY4g0G6kMNdc+aC+58yU7lfZEltiJQq2xlMRdSMU9ScVH
8LkH09YpHyeV9mRD2nsx7RJNW02lfSCVkQ/zHG/Rc+wWR9WKvsBb9ba/4Abys42SdtiAMfzp5w/9
EOn7C17Ysjp+/NVEpbcpg54+HvrXGP9G4FrNTsufL5vy7uGG8vNtTBu4vh0ctEBlTdOZWQOtp3Wp
649onsEZGnB+zPx0Wad3Dkvm6THtDxip/9c0Ql7/S+U5tf6r58TI+s/jZu5rOLrjiExO1zkLfvs0
XlNzxbneeB135EgGr8ekeJV61Ou467P0OivNq1e9rs/Sa17jNd1zfu3MzK9imlePeu3MzK9Silev
+bUzM7/KGi/9TM2189rFsng9SufVc37tysyv2RSvXjHclYnh/jSvHsvGrswyP5fiVe5Vrxuy9DqQ
5tWrXjdk6XVmitdUr3rdmKXXIzVe+r7itfM6gWXxulDjpZ8Zu3ZeuzN5nZ3i1Wt+7R7Iyq/zU7x6
za/dg1l6PTbNq1e9BrP0elyK13SvesWTrzqvC3RePdvD3UeyeD1a42X3zOvETF5TaV495teJmW3l
dIpXr3b+xEw7P4O8qosw3VCeKnYxPuRx0zz2IIshDKNzDXiWF47BYd3mM5B30/FcYD6rznXsMvGG
uES+ouQ/eAeyn4+co9ijlt/afoXh43HabfB9oLoghqOMfLWAsEcR2Z+ASrFo/QY+X0ieLyDPjyO6
Hg/f7Hi+sKbvMD9cYjV3yXYOMzcIYl7Q/8f1+LjGh87HXC/dG6R7o3Rvki6ueT6VyTndih/Kr29h
rRM9gJpixG23DyFfKAP8pUf84rwUcibXyDlM/cO1KlfxsKdqYZDuD1j6b0C+L2jvB+X7Ae39kHxP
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
VhgAACBAAAATAAAAAAAAAAAAAACkAcBKAABmaWxlcy9zMi1mYW4taGRkLnNoUEsBAhQAFAAAAAgA
AAAhXJSletqYAAAAtwAAABgAAAAAAAAAAAAAAKQBR2MAAGZpbGVzL3MyLWZhbi1oZGQuc2Vydmlj
ZVBLAQIUABQAAAAIAAAAIVyRphAviwAAAKEAAAAWAAAAAAAAAAAAAACkARVkAABmaWxlcy9zMi1m
YW4taGRkLnRpbWVyUEsBAhQAFAAAAAgAAAAhXFKPG9R3AAAAiwAAABkAAAAAAAAAAAAAAKQB1GQA
AGZpbGVzL2ZuRW52LnJlZmVyZW5jZS50eHRQSwECFAAUAAAACAAAACFcq+nST6EDAAB9BgAAHQAA
AAAAAAAAAAAApAGCZQAAZmlsZXMvczItdGhlcm1hbC1jYXAtZ3VhcmQuc2hQSwECFAAUAAAACAAA
ACFcfsf7lpkAAAC+AAAAIgAAAAAAAAAAAAAApAFeaQAAZmlsZXMvczItdGhlcm1hbC1jYXAtZ3Vh
cmQuc2VydmljZVBLAQIUABQAAAAIAAAAIVwS3vWJjAAAAKYAAAAgAAAAAAAAAAAAAACkATdqAABm
aWxlcy9zMi10aGVybWFsLWNhcC1ndWFyZC50aW1lclBLAQIUABQAAAAIAAAAIVzpaCL04gEAAJ8C
AAAKAAAAAAAAAAAAAACkAQFrAABSRUFETUUudHh0UEsFBgAAAAANAA0AhAMAAAttAAAAAA==
