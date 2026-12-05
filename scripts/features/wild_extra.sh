#!/usr/bin/env bash
# WildKernels 额外小补丁：调度扫描顺序 / clear_page 对齐（已固化到 other_patch/wild/）
# 开关：WILD_EXTRA_ENABLE（默认 true）
set -euo pipefail
WS="${GITHUB_WORKSPACE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export GITHUB_WORKSPACE="$WS"
source "$WS/scripts/common.sh"

if [ "${WILD_EXTRA_ENABLE:-true}" != "true" ]; then
  info "[WILD_EXTRA] 未启用，跳过"
  exit 0
fi

# 2 个补丁已固化到 other_patch/wild/，不再依赖构建机缓存
COMMON="$WS/kernel_workspace/common"
[ -d "$COMMON" ] || { warn "[WILD_EXTRA] 内核目录不存在"; exit 0; }
cd "$COMMON"

# use_unlikely_wrap_cpufreq 已移除：它改的是 cpumask_min_limit_store[]，只存在于
# add_limitation_scaling_min_freq 特性里（我们未启用），无依赖时永远无法应用。
for p in adjust_cpu_scan_order clear_page_16bytes_align; do
  f="$GITHUB_WORKSPACE/other_patch/wild/$p.patch"
  if [ ! -f "$f" ]; then
    warn "[WILD_EXTRA] 缺少 $f，跳过"
    continue
  fi
  if patch -p1 --forward -F 3 < "$f" >/dev/null 2>&1; then
    info "[WILD_EXTRA] 已应用 $p"
  else
    warn "[WILD_EXTRA] $p 应用失败或已存在，跳过"
  fi
done
exit 0