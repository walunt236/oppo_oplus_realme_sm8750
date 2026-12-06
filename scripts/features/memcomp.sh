#!/usr/bin/env bash
set -euo pipefail

WS="${GITHUB_WORKSPACE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export GITHUB_WORKSPACE="$WS"
source "$WS/scripts/common.sh"

if [[ "${MEMCOMP_ENABLE:-false}" != "true" ]]; then
  info "[FEATURE] memcomp 未启用，跳过"
  exit 0
fi

# memcomp-overlay.tar.gz 会整文件覆盖 fs/proc/task_mmu.c，与 SUSFS 补丁互斥
if [[ "${SUSFS_ENABLE:-false}" == "true" && "${KSU_TYPE:-none}" != "none" ]]; then
  die "[FEATURE] MEMCOMP 与 SUSFS 互斥（memcomp-overlay 会覆盖 fs/proc/task_mmu.c 中的 SUSFS 钩子），请勿同时开启"
fi

COMMON="$WS/kernel_workspace/common"
OVERLAY="$WS/other_patch/memcomp/memcomp-overlay.tar.gz"

[[ -f "$OVERLAY" ]] || die "[FEATURE] memcomp overlay 缺失: $OVERLAY"

# --touch: 解包文件 mtime 取当前时间，避免旧 out/*.o 被 make 判定为最新而跳过重编
tar --touch -xzf "$OVERLAY" -C "$COMMON"
info "[FEATURE] memcomp overlay 已应用"
