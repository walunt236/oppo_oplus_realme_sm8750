#!/usr/bin/env bash
set -euo pipefail

WS="${GITHUB_WORKSPACE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export GITHUB_WORKSPACE="$WS"
source "$WS/scripts/common.sh"

if [[ "${MEMCOMP_ENABLE:-false}" != "true" ]]; then
  info "[FEATURE] memcomp 未启用，跳过"
  exit 0
fi

COMMON="$WS/kernel_workspace/common"
OVERLAY="$WS/other_patch/memcomp/memcomp-overlay.tar.gz"

[[ -f "$OVERLAY" ]] || die "[FEATURE] memcomp overlay 缺失: $OVERLAY"

tar -xzf "$OVERLAY" -C "$COMMON"
info "[FEATURE] memcomp overlay 已应用"
