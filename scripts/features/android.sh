#!/usr/bin/env bash
# Android 模块：binder_debug 零开销快速路径补丁
# 来源：Phase 3 实机 AutoFDO（binder_debug 3,147 样本，与 binder_transaction 齐平）
# 开关：无（始终执行）
set -euo pipefail

WS="${GITHUB_WORKSPACE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export GITHUB_WORKSPACE="$WS"
source "$WS/scripts/common.sh"

# ---- 原块开始 ----
# binder_debug：变参函数每次调用都有完整 prologue（paciasp/栈帧/va_list 保存）；
# 改为 unlikely(mask) 判断 + noinline 慢路径，未命中 debug_mask 时零栈帧零 va_list 开销
# （binder_debug_mask 默认 7，不含 BINDER_DEBUG_TRANSACTION 等热路径 flag）。
# binder_alloc.c 的 binder_alloc_debug 已是同款宏，无需改动。
info "应用 binder_debug 零开销快速路径补丁..."
cd "$GITHUB_WORKSPACE/kernel_workspace"
apply_patch_file "other_patch/android/binder_debug_fastpath.patch" /tmp/binder_debug.patch strict "binder_debug 快速路径补丁"
# ---- 原块结束 ----
