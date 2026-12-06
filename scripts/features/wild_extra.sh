#!/usr/bin/env bash
# WildKernels 额外小补丁：clear_page 16 字节对齐（已固化到 other_patch/wild/）
# 开关：WILD_EXTRA_ENABLE（默认 true）
set -euo pipefail
WS="${GITHUB_WORKSPACE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export GITHUB_WORKSPACE="$WS"
source "$WS/scripts/common.sh"

if [ "${WILD_EXTRA_ENABLE:-true}" != "true" ]; then
  info "[WILD_EXTRA] 未启用，跳过"
  exit 0
fi

COMMON="$WS/kernel_workspace/common"
[ -d "$COMMON" ] || { warn "[WILD_EXTRA] 内核目录不存在"; exit 0; }
cd "$COMMON"

# adjust_cpu_scan_order 已移除：commit 20e508d375c0 自 Linux 6.3 起已在主线合入。
# use_unlikely_wrap_cpufreq 已移除：目标函数在当前树未启用。
PATCH_NAME="clear_page_16bytes_align"
PATCH_FILE="$GITHUB_WORKSPACE/other_patch/wild/${PATCH_NAME}.patch"
if [ ! -f "$PATCH_FILE" ]; then
  warn "[WILD_EXTRA] 缺少 $PATCH_FILE，跳过"
  exit 0
fi
if patch -p1 --forward -F 3 < "$PATCH_FILE" > "/tmp/wild_extra_${PATCH_NAME}.log" 2>&1; then
  info "[WILD_EXTRA] 已应用 $PATCH_NAME"
else
  warn "[WILD_EXTRA] $PATCH_NAME 应用失败或已存在，跳过（明细 /tmp/wild_extra_${PATCH_NAME}.log）"
fi
exit 0
