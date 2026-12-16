#!/bin/sh
#S2PKG:type=s2-base-pkg ver=1.0.8
# =============================================================================
# s2-base-pkg 基础包 1.0.8 —— 参考库落地 + 只读自检（不含自愈，自愈由 A/B/C 包负责）
#
# 参考库：/var/lib/s2-ref/s2-ref-base-1.0.8.zip   （唯一真源，444）
#   files/rk3568-wocyber-s2-r2.dtb        74788 B  sha256 db5c54bdd74c5ab02ff39d886b537846a91f3fe2241d4e7302e678f83e40a785
#   files/board.json      94 B  sha256 2d28a64fca119aec8f09ab577082a452c066308db48f6c762fe04f4cd8b891c9
#   files/s2-rtc-first.conf        306 B  sha256 072d55318d3a0acd2dfa82a79e00d2a837dceaa8d58de0f47dfa7635e69d2f3d
#   files/scsi-rescan.service       814 B  sha256 e194ac5baa841215b707040cd1892710c88f515aeee750dbaeb956d62c90e9a6
#   files/fnEnv.reference.txt  仅审计留档，永不参与部署
#   manifest.json        每项 action / dst / mode / sha256
#
# fnEnv.txt 特殊：只 setkey 改 fdtfile= 一行，绝不整文件覆盖
#   （kernelfile=vmlinuz-... 随 OTA 换内核，覆盖会直接让机器起不来）
#
# 用法：
#   sudo bash s2-base-pkg-1.0.8.run             交互菜单（脚本窗口专用：不能带参数，所以无参即进菜单）
#   sudo bash s2-base-pkg-1.0.8.run --status    只读自检，退出码 0=全对 1=有偏差
#   sudo bash s2-base-pkg-1.0.8.run --apply     非交互安装/修复
#   sudo bash s2-base-pkg-1.0.8.run --uninstall      已禁用：基础包不可卸载，只提示升级/回退路径
#   sudo bash s2-base-pkg-1.0.8.run --with-guard 已移除（1.0.1 起）：守卫职责移交自愈 A/B/C，只打印迁移提示
#   bash s2-base-pkg-1.0.8.run --check          只验包体，不需要 root
# =============================================================================
set -u

VER='1.0.8'
LIB='/var/lib/s2-ref'
MIGMARK='/run/s2-heal-installing'                 # 安装窗口标记：自愈引擎看到它就让路

# 只删自己写的窗口标记（别人接管了就不动）
release_mark() {
  if [ -f "$MIGMARK" ] && [ "$(head -n 1 "$MIGMARK" 2>/dev/null)" = "$$" ]; then
    rm -f "$MIGMARK" 2>/dev/null || true
  fi
}
ZIPNAME='s2-ref-base-1.0.8.zip'
RUNNAME='s2-base-pkg-1.0.8.run'
ZIP_SHA256='d2a0e0dc991d687fcc8822464bf75d5d7223d956bcfed81099109f172f5a6beb'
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
uExOkO6uJA7uiQ70QsF+D8vkqAwbFWeKifSWPDYkxuLcLvCD9dFbER9xBrU729V7jG7PoD5WR1zE
WEjXX+6RKOAeibXOoH4zwaK3s7aFnv07O53rOd5HPd/SXz37d3Y613Oij3q+tb969u/sdK4n0uqH
nniHeTd65uzLLOg6L/a1reLJgGadny5d3F+zls5v60FnTcc+ttNGbjtdr45/1j8d+9hGG7ltdL06
vn0dOq7VRhf72kYbuW10vXq+o396HtT3rPempxw4Zeh5lXQrXer5zv7q2ce22cxtm+vVE8+B7ZOe
fWyfzdz2uV49/7y/evaxfTZz2+d69XxXX/RcPsL1nNPfq59m0rNu110+ZXQa/gJ+Ravqd4OkkIz5
cT/1A+QP9Ht25Mb7SbeBnnDqHAzYtW9gca885pe6Dd226VffIWniecCnkzTD4+p5Y1sB178gfphl
vpv4n8fWnB8M3kjS4HzqBA1L/b36xrC8MRdLeWdD4TkbxJLcqZuJ5WfWieV7+oAlfrONWOpnW+41
YemEnqWdLZng+DwKI+oYt7kjiYypcyxRDxM2H2EEG3I+pb4GkP0doTh+U2o5o6yVGHWs5umIJ0sn
Om7BepBeV47r0IlSl2tz9F3PeZy35+hMy/iJRgxme8Tgpg1hIO8UKjyzTxh8tEsMLkMM5D30gIC+
39r4jYtMn9b/hSn9R4ie+O5A3NXO89O1rZ1clN/CZyycNo8qVqbnivRbH7pu8zymvFPYCnq/N/Er
9//lfU8HuhWWG2HLggMzlXgF/6x1Glj3eJ9Gcy9i2mgtEbLroSvo3IeR9UxSPvr+7/WVz4tyywf3
KnZRPqW88nm+oXze32X59FoeH9BwPKVP5XEyLY+mV3daQbzubywDLY1hXTY+u0b6xfvIAeKfIH5w
ztRk+kuQZanpNeC+Nu3MmxMUmSCRtWDXk/KM68TvvsIQelNZ3p+UJbVZ+6WLZyDwv63vStJt/Wsp
H/5NEMw/o+lFzvMQZ30QDISeZyDuka7uwekN6noMS9+s6wMMuoI9daRb7ULXiQ3oqug2s1Hd8FYX
s277MnRzpbvYhW7zPZbjJ3RdN1pnj3VydT09Q9cl6eL3xHm6XtWjrj/TdT24UV1XcnV9YIaunnTx
nuQ8XY/2qOvPUdems8iNbLtWs9q4OoK8v6zl+VA6T71Rd5U839Xy/JU5j1UNOlbN7bg1q5SVf+vP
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
