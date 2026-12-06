#!/usr/bin/env bash
# Droidspaces 模块：容器支持补丁（SysV IPC KABI / OPlus BSP / ntsync / evdi）
# 开关：DROIDSPACES_ENABLE=false|standard|extend（默认 false，false 时跳过）
set -euo pipefail

WS="${GITHUB_WORKSPACE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export GITHUB_WORKSPACE="$WS"
source "$WS/scripts/common.sh"

DROIDSPACES_ENABLE="${DROIDSPACES_ENABLE:-false}"
if [[ "$DROIDSPACES_ENABLE" == "false" ]]; then
  info "[DROIDSPACES] 未启用，跳过"
  exit 0
fi

info "启用 Droidspaces 容器支持（$DROIDSPACES_ENABLE）..."
cd "$GITHUB_WORKSPACE/kernel_workspace"
# fix_sysvipc_kabi 保护 struct task_struct KMI 布局（CONFIG_SYSVIPC=y 依赖），必须 strict
apply_patch_file "other_patch/droidspaces/fix_sysvipc_kabi_6_7_8.patch" /tmp/fix_sysvipc.patch strict "fix_sysvipc_kabi 补丁"
apply_patch_file "other_patch/droidspaces/fix_oplus_bsp_midas.patch" /tmp/fix_midas.patch nonstrict "fix_oplus_bsp_midas 补丁"

cp "$GITHUB_WORKSPACE/other_patch/droidspaces/ntsync_base.patch" /tmp/ntsync_base.patch
KVER="${KERNEL_VERSION:-6.6}"
if cp "$GITHUB_WORKSPACE/other_patch/droidspaces/ntsync_compat_android15-$KVER.patch" /tmp/ntsync_compat.patch 2>/dev/null; then
  ( cd ./common && patch -p1 -N -t -F 3 < /tmp/ntsync_base.patch > /tmp/ntsync.log 2>&1 ) || true
  ( cd ./common && patch -p1 -N -t -F 3 < /tmp/ntsync_compat.patch >> /tmp/ntsync.log 2>&1 ) || true
  if [ -f ./common/drivers/misc/ntsync.c ] && grep -q 'CONFIG_NTSYNC' ./common/drivers/misc/Makefile 2>/dev/null; then
    info "ntsync 已就位（Wine/Proton 同步原语）"
  else
    warn "ntsync 补丁未完全生效（明细 /tmp/ntsync.log）"
  fi
else
  warn "缺少 ntsync_compat_android15-$KVER.patch，跳过 ntsync 集成"
fi

if [[ "$DROIDSPACES_ENABLE" == "extend" ]]; then
  apply_patch_file "other_patch/droidspaces/evdi_drm.patch" /tmp/evdi_drm.patch nonstrict "evdi_drm 补丁"
fi
