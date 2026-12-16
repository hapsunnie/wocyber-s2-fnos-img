#!/bin/bash
# ==============================================================================
# fnOS S2 (RK3568 / RKNPU lite) NPU 修复 —— 开启 / 修复 / 停止 / 卸载
# ------------------------------------------------------------------------------
# 解决的问题（根因）：
#   fnOS 的 ai_manager 会向模型子进程下发 --rknn_core_mask，而 RK3568 是
#   RKNPU lite，不支持这个参数；下发失败后 ai_manager 把它记进 failedBootCmdCache，
#   永久降级成 ONNX（重启也清不掉）—— 表现为监控面板 NPU 恒 0%、
#   相册「使用人脸识别」跑在 CPU 上。
#
# 本脚本只做一件事：在三个模型子进程前面套同名包装器
#   com.trim.txt2vec  txt2vec.bin  剥掉 core_mask
#   com.trim.img2vec  img2vec.bin  剥掉 core_mask
#   com.trim.face_det face_det.bin 把 ONNX 启动命令改写成 RKNN
# 原程序一律备份为 *.real，不动内核 / DTB / /boot / 服务单元。
#
# 动作：
#   status     只读检测：内核是否漂移、包装器还在不在、问题是否仍存在
#   enable     开启（=install，幂等）：装包装器并重启 ai_manager
#   repair     修复：适合 OTA 换内核 / 覆盖 /usr/trim 之后重打；等价于 enable，
#              但会先跑一遍检测并把「这次到底改了什么」写清楚
#   stop       停止：把三处还回官方原版（保留 .real），ai_manager 重启
#   uninstall  卸载：stop + 清掉状态留痕（应用中心卸载时走这个）
#
# 兼容旧名：install -> enable，rollback -> uninstall
#
# 用法：sudo bash fnos_s2_npu_fix.sh [status|enable|repair|stop|uninstall]
# ==============================================================================

set -u

SCRIPT_VER=1.1.0
MARKER='@@S2NPUFIX-WRAPPER@@'

ACTION="${1:-status}"
case "$ACTION" in
  install)  ACTION=enable ;;
  fix)      ACTION=repair ;;
  rollback) ACTION=uninstall ;;
esac
SCRIPT_NAME="$(basename "$0")"

AI_DIR=/usr/trim/lib/ai_manager
FACE_BIN="$AI_DIR/com.trim.face_det/cp311/face_det.bin"
TXT_BIN="$AI_DIR/com.trim.txt2vec/cp311/txt2vec.bin"
IMG_BIN="$AI_DIR/com.trim.img2vec/cp311/img2vec.bin"
BINS="$FACE_BIN $TXT_BIN $IMG_BIN"

RKROOT=/var/apps/trim.ai-runtime-rk3568/target
RKMODELS="$RKROOT/models"
RKPENV="$RKROOT/penv/lib/python3.11/site-packages"

STATE_DIR=/var/lib/s2npufix
STATE="$STATE_DIR/state"
LOG=/tmp/fnos_s2_npu_fix.log

log() { echo "[$(date '+%F %T')] $*"; }
say() { echo "$*"; }

# ------------------------------------------------------------------------------
# 基础判定：一个目标当前是什么货色
#   输出 native / wrapper / legacy-wrapper / missing / unknown
# ------------------------------------------------------------------------------
kind_of() {
  local bin="$1"
  [ -f "$bin" ] || { echo missing; return; }
  if head -c 4 "$bin" 2>/dev/null | grep -qa ELF; then
    echo native; return
  fi
  if grep -qa "$MARKER" "$bin" 2>/dev/null; then
    echo wrapper; return
  fi
  if head -n 1 "$bin" 2>/dev/null | grep -qa '^#!.*sh'; then
    echo legacy-wrapper; return
  fi
  echo unknown
}

sz() { stat -c%s "$1" 2>/dev/null || echo 0; }
mtime() { stat -c%y "$1" 2>/dev/null | cut -d. -f1; }

# core_mask 证据：在「真正的原程序」和同目录运行库里找
core_mask_hits() {
  local hits=0 f
  for f in "$TXT_BIN.real" "$TXT_BIN" "$IMG_BIN.real" "$IMG_BIN" \
           "$AI_DIR/com.trim.face_det/cp311/lib/insight_rknn.cpython-311-aarch64-linux-gnu.so" \
           "$AI_DIR/com.trim.txt2vec/cp311/lib/rknn_session.cpython-311-aarch64-linux-gnu.so" \
           "$AI_DIR/com.trim.img2vec/cp311/lib/rknn_session.cpython-311-aarch64-linux-gnu.so"; do
    [ -f "$f" ] || continue
    if head -c 4 "$f" 2>/dev/null | grep -qa ELF; then
      # 包装器是 shell 脚本，不参与计数
      grep -qa 'core_mask' "$f" 2>/dev/null && hits=$((hits + 1))
    else
      grep -qa 'core_mask' "$f" 2>/dev/null && hits=$((hits + 1))
    fi
  done
  echo "$hits"
}

state_get() { sed -n "s/^$1=//p" "$STATE" 2>/dev/null | head -1; }

# ------------------------------------------------------------------------------
# 检测报告（只读，全部动作都会先跑一遍）
# ------------------------------------------------------------------------------
report() {
  local hits kind n_ok=0 n_wrap=0
  local kstate kcur

  kcur="$(uname -r)"
  kstate="$(state_get kernel)"

  say "==================== S2 NPU 修复 · 检测 ===================="
  say "脚本版本    : $SCRIPT_VER"
  say "机型        : $(tr -d '\0' < /proc/device-tree/model 2>/dev/null || echo 未知)"
  say "compatible  : $(tr '\0' ' ' < /proc/device-tree/compatible 2>/dev/null | sed 's/ $//')"
  say "当前内核    : $kcur"
  if [ -n "$kstate" ]; then
    say "打补丁时内核: $kstate"
    if [ "$kstate" != "$kcur" ]; then
      say "  ! 内核已变（很可能做过 OTA）：旧包装器多半被 /usr/trim 覆盖，需要「修复」"
    fi
  else
    say "打补丁时内核: （无记录）"
  fi

  say ""
  say "---- 三处目标现状 ----"
  for b in $BINS; do
    kind="$(kind_of "$b")"
    local name="${b#/usr/trim/lib/ai_manager/}"
    case "$kind" in
      native)
        say "  $name"
        say "      状态=原生 ELF（未修复）  大小=$(sz "$b")  时间=$(mtime "$b")"
        [ -f "$b.real" ] && say "      ! 有 .real 备份却又变回原生（官方覆盖？）"
        ;;
      wrapper)
        n_wrap=$((n_wrap + 1))
        say "  $name"
        say "      状态=本版包装器（已修复）  大小=$(sz "$b")  时间=$(mtime "$b")"
        say "      原程序备份=$( [ -f "$b.real" ] && echo "$(sz "$b.real") B" || echo '缺失！')"
        ;;
      legacy-wrapper)
        n_wrap=$((n_wrap + 1))
        say "  $name"
        say "      状态=旧版包装器（可执行但无版本标记，建议修复刷新）  大小=$(sz "$b")"
        say "      原程序备份=$( [ -f "$b.real" ] && echo "$(sz "$b.real") B" || echo '缺失！')"
        ;;
      missing)
        say "  $name"
        say "      状态=缺失（这台机器可能没有该子进程）"
        ;;
      *)
        say "  $name"
        say "      状态=异常（非 ELF 也不是本脚本写的包装器）  大小=$(sz "$b")"
        say "      为避免破坏，任何动作都会跳过这一处"
        ;;
    esac
    [ "$kind" = native ] && n_ok=$((n_ok + 1))
  done

  say ""
  say "---- 问题是否仍存在 ----"
  hits="$(core_mask_hits)"
  say "  core_mask 证据 : $hits 处"
  if [ "$hits" -ge 1 ]; then
    say "  判定           : 问题仍在（ai_manager 依旧会下发 RKNPU lite 不支持的 core_mask）"
  else
    say "  判定           : 未见 core_mask —— 官方可能已修，本补丁可以停用"
  fi

  say ""
  say "---- 依赖与服务 ----"
  say "  ai_manager     : $(systemctl is-active ai_manager 2>/dev/null || echo unknown)"
  say "  AI Runtime     : $( [ -d "$RKROOT" ] && echo 在位 || echo 缺失)"
  say "  rknn 模型      : face_det=$( [ -f "$RKMODELS/face_det.rk3568.rknn" ] && echo 有 || echo 无) face_rec=$( [ -f "$RKMODELS/face_rec.rk3568.rknn" ] && echo 有 || echo 无)"
  say "  NPU 负载       : $(cat /proc/rknpu/load 2>/dev/null || echo '（无 /proc/rknpu/load）')"

  say ""
  say "---- 结论 ----"
  if [ "$n_wrap" = 3 ]; then
    if [ -n "$kstate" ] && [ "$kstate" != "$kcur" ]; then
      say "  已被 OTA 覆盖的可能性高（内核变了）→ 建议「修复」"
    else
      say "  已修复：三处包装器在位，ai_manager=$(systemctl is-active ai_manager 2>/dev/null)"
    fi
  elif [ "$n_wrap" -ge 1 ]; then
    say "  半修复：$n_wrap/3 处是包装器 → 建议「修复」补齐"
  else
    say "  未修复：三处均为原生或缺失"
  fi
  say "==========================================================="
}

# ------------------------------------------------------------------------------
# 备份原始二进制：只在当前确实是 ELF 且没有 .real 时备份。
# 重复执行不会把包装器误当原程序备份。
# ------------------------------------------------------------------------------
backup_real() {
  local bin="$1"
  [ -f "$bin" ] || return 1
  [ -e "${bin}.real" ] && { log "备份已存在，跳过: ${bin}.real"; return 0; }
  if head -c 4 "$bin" 2>/dev/null | grep -qa ELF; then
    cp -a "$bin" "${bin}.real"
    log "已备份原程序: ${bin}.real（$(sz "${bin}.real") B）"
    return 0
  fi
  log "WARN: $bin 不是 ELF 且无 .real，跳过该处以免破坏"
  return 1
}

# ------------------------------------------------------------------------------
# 包装器 1/2：剥掉 RK3568 不支持的 --rknn_core_mask
# ------------------------------------------------------------------------------
install_strip_wrapper() {
  local bin="$1" kind
  [ -f "$bin" ] || { log "SKIP 不存在: $bin"; return 0; }
  kind="$(kind_of "$bin")"
  case "$kind" in
    unknown) log "SKIP 异常态（非 ELF 非本脚本包装器）: $bin"; return 0 ;;
    native)  backup_real "$bin" || return 0 ;;
    *)       : ;;   # wrapper / legacy-wrapper：直接刷新
  esac
  rm -f "$bin"
  cat > "$bin" <<WRAP
#!/bin/bash
# $MARKER v$SCRIPT_VER
# RK3568 = RKNPU lite，不支持 --rknn_core_mask；剥掉后再交给原程序。
args=(); skip=0
for a in "\$@"; do
  if [ "\$skip" = 1 ]; then skip=0; continue; fi
  case "\$a" in
    --rknn_core_mask) skip=1; continue ;;
    --rknn_core_mask=*) continue ;;
  esac
  args+=("\$a")
done
exec "\$(dirname "\$0")/\$(basename "\$0").real" "\${args[@]}"
WRAP
  chmod 755 "$bin"
  log "已安装 core_mask 剥除包装器: $bin（$(sz "$bin") B）"
}

# ------------------------------------------------------------------------------
# 包装器 3：把 ai_manager 下发的 ONNX 启动命令改写成 RKNN
# ------------------------------------------------------------------------------
install_face_converter() {
  local bin="$FACE_BIN" kind
  [ -f "$bin" ] || { log "SKIP 不存在: $bin"; return 0; }
  kind="$(kind_of "$bin")"
  case "$kind" in
    unknown) log "SKIP 异常态: $bin"; return 0 ;;
    native)  backup_real "$bin" || return 0 ;;
    *)       : ;;
  esac
  rm -f "$bin"
  cat > "$bin" <<WRAP
#!/bin/bash
# $MARKER v$SCRIPT_VER
# RK3568 is RKNPU lite. fnOS ai_manager permanently degrades to ONNX after
# core_mask boot failures. This wrapper converts its ONNX boot cmd to RKNN
# so face detection actually runs on the NPU.
REAL="\$(dirname "\$0")/\$(basename "\$0").real"
RKROOT=$RKROOT
RKMODELS="\$RKROOT/models"
RKPENV="\$RKROOT/penv/lib/python3.11/site-packages"

is_onnx=0; skip_next=0; sock=""; loglvl="info"; args=()
for a in "\$@"; do
  if [ "\$skip_next" = 1 ]; then skip_next=0; continue; fi
  case "\$a" in
    ONNX) is_onnx=1; args+=("\$a"); continue ;;
    --rknn_core_mask) skip_next=1; continue ;;
    --rknn_core_mask=*) continue ;;
    --socket_path=*) sock="\${a#--socket_path=}" ;;
    --log_level=*)   loglvl="\${a#--log_level=}" ;;
  esac
  args+=("\$a")
done

if [ "\$is_onnx" = 1 ] \\
   && [ -f "\$RKMODELS/face_det.rk3568.rknn" ] \\
   && [ -f "\$RKMODELS/face_rec.rk3568.rknn" ]; then
  export PYTHONPATH="\$RKPENV"
  export LD_LIBRARY_PATH="/usr/trim/lib:\$RKROOT/lib:\${LD_LIBRARY_PATH}"
  [ -z "\$sock" ] && sock=/run/com.trim.face_det_internal.sock
  echo "[face_det wrapper] \$(date '+%F %T') converting ONNX -> RKNN (RK3568)" >> /tmp/face_det_wrapper.log
  exec "\$REAL" --model_format RKNN \\
    --det_rknn_model "\$RKMODELS/face_det.rk3568.rknn" \\
    --rec_rknn_model "\$RKMODELS/face_rec.rk3568.rknn" \\
    --log_level "\$loglvl" --socket_path "\$sock"
fi
exec "\$REAL" "\${args[@]}"
WRAP
  chmod 755 "$bin"
  log "已安装 ONNX->RKNN 转换包装器: $bin（$(sz "$bin") B）"
}

# ------------------------------------------------------------------------------
# 状态留痕
# ------------------------------------------------------------------------------
write_state() {
  local mode="$1" rc="$2" kind
  mkdir -p "$STATE_DIR" 2>/dev/null
  {
    echo "app=s2npufix"
    echo "version=$SCRIPT_VER"
    echo "mode=$mode"
    echo "updated_at=$(date '+%F %T')"
    echo "kernel=$(uname -r)"
    echo "core_mask_hits=$(core_mask_hits)"
    echo "rc=$rc"
    for b in $BINS; do
      kind="$(kind_of "$b")"
      echo "$(basename "$(dirname "$(dirname "$b")")")/$(basename "$b")=${kind},$(sz "$b")"
    done
  } > "$STATE" 2>/dev/null
}

# ------------------------------------------------------------------------------
# 开启 / 修复
# ------------------------------------------------------------------------------
do_enable() {
  local before_face before_txt before_img changed=0
  before_face="$(kind_of "$FACE_BIN")"; before_txt="$(kind_of "$TXT_BIN")"; before_img="$(kind_of "$IMG_BIN")"

  log "---- 依赖检查 ----"
  if [ -f "$RKMODELS/face_det.rk3568.rknn" ] && [ -f "$RKMODELS/face_rec.rk3568.rknn" ]; then
    log "rknn 模型在位: $(ls -lh "$RKMODELS/face_det.rk3568.rknn" | awk '{print $5}') / $(ls -lh "$RKMODELS/face_rec.rk3568.rknn" | awk '{print $5}')"
  else
    log "WARN: rknn 模型缺失（$RKMODELS），ONNX->RKNN 转换不会触发"
  fi

  log "---- 停 ai_manager ----"
  systemctl stop ai_manager 2>/dev/null || true
  sleep 2
  pkill -f "$FACE_BIN" 2>/dev/null || true
  pkill -f "$TXT_BIN"  2>/dev/null || true
  pkill -f "$IMG_BIN"  2>/dev/null || true
  sleep 1

  log "---- 装包装器 ----"
  install_strip_wrapper "$TXT_BIN"
  install_strip_wrapper "$IMG_BIN"
  install_face_converter

  log "---- 起 ai_manager ----"
  systemctl start ai_manager 2>/dev/null || true
  systemctl restart sysinfo_service resmon_service 2>/dev/null || true
  sleep 4

  # 逐处复核：期望 wrapper + .real 在位
  local bad=0 b k
  log "---- 落地复核 ----"
  for b in $BINS; do
    [ -f "$b" ] || continue
    k="$(kind_of "$b")"
    if [ "$k" = wrapper ] && [ -f "$b.real" ]; then
      log "  OK   ${b#/usr/trim/lib/ai_manager/}  包装器 $(sz "$b") B / 备份 $(sz "$b.real") B"
    else
      log "  FAIL ${b#/usr/trim/lib/ai_manager/}  现状=$k  备份=$([ -f "$b.real" ] && echo 有 || echo 无)"
      bad=$((bad + 1))
    fi
  done
  [ "$before_face" != wrapper ] && changed=$((changed + 1))
  [ "$before_txt"  != wrapper ] && changed=$((changed + 1))
  [ "$before_img"  != wrapper ] && changed=$((changed + 1))
  log "本次实际更换/刷新: $changed 处"
  log "ai_manager: $(systemctl is-active ai_manager 2>/dev/null)  NPU负载: $(cat /proc/rknpu/load 2>/dev/null || echo n/a)"

  write_state "enabled" "$([ "$bad" = 0 ] && echo 0 || echo 1)"
  log "========== $ACTION 完成 =========="
  log "下一步：去相册重新点一次「使用人脸识别」，然后执行"
  log "  grep -aE 'model_format:|RKNN pools' /usr/trim/logs/ai_manager/com.trim.face_det/stdout.log | tail -5"
  log "  看到 model_format:RKNN 与 RKNN pools loaded 即表示走 NPU 成功"
  [ "$bad" = 0 ] || return 1
  return 0
}

# ------------------------------------------------------------------------------
# 停止 / 卸载
# ------------------------------------------------------------------------------
do_stop() {
  local restored=0 left=0 b
  log "---- 停 ai_manager ----"
  systemctl stop ai_manager 2>/dev/null || true
  sleep 2

  for b in $BINS; do
    if [ -e "${b}.real" ]; then
      mv -f "${b}.real" "$b"
      chmod 755 "$b"
      log "已还原: ${b#/usr/trim/lib/ai_manager/}（$(sz "$b") B）"
      restored=$((restored + 1))
    elif [ "$(kind_of "$b")" = wrapper ] || [ "$(kind_of "$b")" = legacy-wrapper ]; then
      log "!! 无 .real 可还原，仍是包装器: ${b#/usr/trim/lib/ai_manager/}（需重装 AI 组件或手动处理）"
      left=$((left + 1))
    fi
  done

  log "---- 起 ai_manager ----"
  systemctl start ai_manager 2>/dev/null || true
  systemctl restart sysinfo_service resmon_service 2>/dev/null || true
  sleep 3
  log "已还原 $restored 处，残留 ${left} 处；ai_manager=$(systemctl is-active ai_manager 2>/dev/null)"
  write_state "stopped" "$([ "$left" = 0 ] && echo 0 || echo 1)"
  log "========== stop 完成 =========="
  [ "$left" = 0 ] || return 1
  return 0
}

do_uninstall() {
  do_stop
  local rc=$?
  rm -f "$STATE" 2>/dev/null
  log "已清理状态留痕: $STATE"
  log "========== uninstall 完成 =========="
  return "$rc"
}

# ------------------------------------------------------------------------------
# 入口
# ------------------------------------------------------------------------------
if [ "$(id -u)" -ne 0 ]; then
  echo "ERROR: 需要 root，请用: sudo bash $SCRIPT_NAME $ACTION" >&2
  exit 1
fi

case "$ACTION" in
  status)
    report
    exit 0
    ;;
  enable|repair|stop|uninstall)
    exec > >(tee -a "$LOG") 2>&1
    log "========== $ACTION 开始（脚本 $SCRIPT_VER） =========="
    report
    case "$ACTION" in
      enable|repair) do_enable ;;
      stop)          do_stop ;;
      uninstall)     do_uninstall ;;
    esac
    exit $?
    ;;
  *)
    echo "用法: sudo bash $SCRIPT_NAME [status|enable|repair|stop|uninstall]" >&2
    echo "  status    只读检测" >&2
    echo "  enable    开启（幂等）" >&2
    echo "  repair    修复（OTA 覆盖 /usr/trim 之后用）" >&2
    echo "  stop      停止：还原官方原版，保留 .real" >&2
    echo "  uninstall 卸载：还原并清掉状态" >&2
    exit 2
    ;;
esac
