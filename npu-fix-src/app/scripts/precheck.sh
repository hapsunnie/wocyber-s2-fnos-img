#!/bin/bash
# ==============================================================================
# 安装闸口（install_init 调用）—— 判断本机是否真的存在这个问题
# ------------------------------------------------------------------------------
# 放行的必要条件（缺一条都不装）：
#   G1 机型是 RK3568（RKNPU lite）      —— core_mask 才是不支持的
#   G2 ai_manager 与三个模型子进程在位
#   G3 AI Runtime（RK3568）已装且有 rknn 模型 —— 没它补丁打了也没模型可用
#   G4 问题存在：程序/库里确实带 core_mask 参数
#      （若三处都检索不到 core_mask，说明这版 ai_manager 已不带该参数，
#        极可能是官方已修复 —— 直接拦住，别装一个不需要的补丁）
# 只输出结论，不改任何东西。退出 0=可装，1=拦住。
# ==============================================================================
set -u

AI_DIR=/usr/trim/lib/ai_manager
FACE_DIR="$AI_DIR/com.trim.face_det/cp311"
TXT_DIR="$AI_DIR/com.trim.txt2vec/cp311"
IMG_DIR="$AI_DIR/com.trim.img2vec/cp311"
FACE_BIN="$FACE_DIR/face_det.bin"
TXT_BIN="$TXT_DIR/txt2vec.bin"
IMG_BIN="$IMG_DIR/img2vec.bin"
RKROOT=/var/apps/trim.ai-runtime-rk3568/target

FAIL=0
ok()   { echo "  [通过] $*"; }
bad()  { echo "  [拦住] $*"; FAIL=1; }
info() { echo "  [信息] $*"; }

echo "========== 安装闸口：S2 NPU 修复 =========="
echo "内核：$(uname -r)"
COMPAT="$(tr '\0' '\n' < /proc/device-tree/compatible 2>/dev/null)"
MODEL="$(tr -d '\0' < /proc/device-tree/model 2>/dev/null)"
echo "机型：${MODEL:-未知}"
echo

# ---- G1 机型 ----
if echo "$COMPAT" | grep -q 'rockchip,rk3568'; then
    ok "RK3568（RKNPU lite）—— core_mask 确实不被支持"
else
    bad "compatible 里没有 rockchip,rk3568，本补丁只针对 RK3568，请勿安装"
fi

# ---- G2 ai_manager 在位 ----
if [ -x /usr/trim/bin/ai_manager ] && [ -f "$FACE_BIN" ]; then
    ok "ai_manager 在位（/usr/trim/bin/ai_manager）"
else
    bad "未找到 ai_manager 或 face_det.bin，这台机器没有可修的东西"
fi
for d in "$FACE_DIR" "$TXT_DIR" "$IMG_DIR"; do
    if [ -d "$d" ]; then
        ok "目录在位：$(basename "$(dirname "$d")")/cp311"
    else
        bad "缺目录：$d"
    fi
done

# ---- G3 AI Runtime ----
if [ -d "$RKROOT" ]; then
    ok "AI Runtime 已安装：$RKROOT"
else
    bad "AI Runtime 未安装（$RKROOT 不存在）—— 请先去应用中心装「AI Runtime (RK3568)」，否则没有 rknn 模型可用"
fi
for m in face_det.rk3568.rknn face_rec.rk3568.rknn; do
    if [ -f "$RKROOT/models/$m" ]; then
        ok "模型在位：$m"
    else
        bad "缺模型：$RKROOT/models/$m（AI Runtime 未装全，补丁打了也不会走 NPU）"
    fi
done

# ---- G4 问题存在性：core_mask 证据 ----
echo
echo "问题存在性判定（在各子进程的原程序 / 同目录运行库里找 core_mask）："
HITS=0
for f in "$TXT_BIN.real" "$TXT_BIN" "$IMG_BIN.real" "$IMG_BIN" \
         "$FACE_DIR/lib/insight_rknn.cpython-311-aarch64-linux-gnu.so" \
         "$TXT_DIR/lib/rknn_session.cpython-311-aarch64-linux-gnu.so" \
         "$IMG_DIR/lib/rknn_session.cpython-311-aarch64-linux-gnu.so"; do
    [ -f "$f" ] || continue
    if grep -qa 'core_mask' "$f" 2>/dev/null; then
        info "证据：${f#/usr/trim/lib/ai_manager/} 内含 core_mask"
        HITS=$((HITS + 1))
    fi
done
if [ "$HITS" -ge 1 ]; then
    ok "问题存在：$HITS 处程序/库带 core_mask 参数，而本机是 RKNPU lite（不支持）→ 会触发 ONNX 降级"
else
    bad "未在任何原程序/库里找到 core_mask —— 这版 ai_manager 可能已被官方修好，本补丁不需要，已阻止安装"
fi

# ---- 现状：三处是否已被包过 ----
echo
echo "三处目标当前状态："
for b in "$FACE_BIN" "$TXT_BIN" "$IMG_BIN"; do
    name="${b#/usr/trim/lib/ai_manager/}"
    if [ ! -f "$b" ]; then
        info "$name → 缺失"
    elif head -c 4 "$b" 2>/dev/null | grep -qa ELF; then
        info "$name → 原生 ELF（未修复）"
    elif [ -f "$b.real" ]; then
        info "$name → 已是包装器（已修复，重装等于刷新包装器）"
    else
        info "$name → 非 ELF 且无 .real（异常态，补丁会跳过这一处以免破坏）"
    fi
done

echo
if [ "$FAIL" = "0" ]; then
    echo "闸口结论：问题存在，允许安装。"
    echo "注意：安装过程会重启 ai_manager，正在跑的人脸识别任务会中断几秒。"
    exit 0
fi
echo "闸口结论：不满足安装条件，已阻止安装。"
echo "若你确认机器上确实有 NPU 不工作的问题，请把上面 [拦住] 的条目连带 uname -r 一起反馈。"
exit 1
