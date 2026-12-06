#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/common.sh"

df -h
export CCACHE_DIR="$HOME/.ccache"
echo "CCACHE_DIR=$CCACHE_DIR" >> "$GITHUB_ENV"
echo "CCACHE_MAXSIZE=$CCACHE_SIZE" >> "$GITHUB_ENV"
echo "CCACHE_BASEDIR=$GITHUB_WORKSPACE" >> "$GITHUB_ENV"
echo "CCACHE_COMPILERCHECK=content" >> "$GITHUB_ENV"
echo "CCACHE_NOHASHDIR=true" >> "$GITHUB_ENV"
echo "CCACHE_NOHARDLINK=true" >> "$GITHUB_ENV"
echo "CCACHE_DIRECT=true" >> "$GITHUB_ENV"
echo "CCACHE_FILECLONE=true" >> "$GITHUB_ENV"
echo "CCACHE_INODECACHE=true" >> "$GITHUB_ENV"
echo "CCACHE_COMPRESSION=true" >> "$GITHUB_ENV"
echo "CCACHE_COMPRESSIONLEVEL=1" >> "$GITHUB_ENV"
echo "CCACHE_UMASK=002" >> "$GITHUB_ENV"
echo "CCACHE_IGNOREOPTIONS=--sysroot*" >> "$GITHUB_ENV"
echo "CCACHE_SLOPPINESS=file_macro,time_macros,include_file_mtime,include_file_ctime,pch_defines,system_headers,locale" >> "$GITHUB_ENV"
if [[ "${CCACHE_DEBUG_INPUT:-false}" == "true" ]]; then
  echo "CCACHE_LOGFILE=$GITHUB_WORKSPACE/kernel_workspace/ccache.log" >> "$GITHUB_ENV"
fi
if grep -q 'depend_mode' < <(ccache --help 2>&1); then
  echo "CCACHE_DEPEND=true" >> "$GITHUB_ENV"
fi

mkdir -p "$CCACHE_DIR"
ccache -M "$CCACHE_SIZE"
ccache -o compression=true
if ! grep -q '^sloppiness' "$CCACHE_DIR/ccache.conf" 2>/dev/null; then
  echo "sloppiness = file_macro,time_macros,include_file_mtime,include_file_ctime,pch_defines,system_headers,locale" >> "$CCACHE_DIR/ccache.conf"
fi

info "ccache 状态:"
ccache -s
