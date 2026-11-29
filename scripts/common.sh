#!/bin/bash
set -euo pipefail

# 参数集中定义（唯一来源）；用 BASH_SOURCE 保证被 source 时路径正确
. "$(dirname "${BASH_SOURCE[0]}")/build.env"

LOG_FILE="${LOG_FILE:-$GITHUB_WORKSPACE/build_summary.log}"

info() { echo "[INFO] $*" | tee -a "$LOG_FILE"; }
warn() { echo "[WARN] $*" | tee -a "$LOG_FILE"; }
error() { echo "[ERROR] $*" | tee -a "$LOG_FILE"; }
die() { error "$*"; exit 1; }

glr() {
  local out
  if out=$(git -c http.proxy= -c https.proxy= -c http.version=HTTP/1.1 -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=30 "$@" 2>&1); then
    printf '%s\n' "$out" >&2
    return 0
  fi
  if [ -n "${PROXY_URL:-}" ]; then
    warn "glr 直连失败，改用代理 $PROXY_URL 重试"
    git -c http.proxy="$PROXY_URL" -c https.proxy="$PROXY_URL" -c http.version=HTTP/1.1 \
        -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=60 "$@"
  else
    warn "glr 直连失败（未配置 PROXY_URL，不再重试）: $(printf '%s\n' "$out" | grep -iE 'fatal|error|timed out|Could not' | tail -1)"
    return 1
  fi
}

gproxy() {
  if [ -n "${PROXY_URL:-}" ]; then
    git -c http.proxy="$PROXY_URL" -c https.proxy="$PROXY_URL" -c http.version=HTTP/1.1 \
        -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=60 "$@"
  else
    git "$@"
  fi
}

PENDING_SYNC="$HOME/.cache_patches/pending_sync"
export PENDING_SYNC  # 由 apply_patches.sh 读取

sync_repo() {
  local url="$1" dir="$2" branch="${3:-main}"
  if [ -d "$dir/.git" ]; then
    # 上游地址可能在 build.env 里改过（例如 SUSFS 官方源迁到 GitLab），
    # 缓存目录沿用旧 remote 会一直 404，这里每次同步前对齐一次
    git -C "$dir" remote set-url origin "$url" 2>/dev/null || true
    if glr -C "$dir" fetch --depth=1 origin "$branch"; then
      git -C "$dir" reset --hard FETCH_HEAD
      info "[动态] $dir 已同步 $branch 最新"
    else
      warn "$dir fetch 失败，使用本地已有版本"
      echo "$url|$dir|$branch" >> /tmp/sync_failed.list
      return 1
    fi
  else
    rm -rf "$dir"
    glr clone --depth=1 "$url" "$dir" -b "$branch" || { error "补丁仓克隆失败: $url ($branch)"; exit 1; }
  fi
}

retry() {
  local label="$1" n="$2" delay="${3:-5}"
  shift 3
  local i=1
  until "$@"; do
    [ "$i" -lt "$n" ] || return 1
    warn "$label 失败(第${i}次)，${delay} 秒后重试..."
    sleep "$delay"
    i=$((i + 1))
  done
}

fetch_gh_file() {
  local repo="$1" path="$2" ref="$3" out="$4"
  curl -fsSL --retry 3 --retry-delay 5 --connect-timeout 10 --max-time 60 -H "Authorization: token ${GH_TOKEN:-}" \
    "https://api.github.com/repos/$repo/contents/$path?ref=$ref" |
    python3 -c 'import sys,json,base64; c=json.load(sys.stdin); open(sys.argv[1],"wb").write(base64.b64decode(c["content"]))' "$out"
}

find_latest() {
  find "$1" -type f -name "$2" 2>/dev/null | sort | tail -n 1 || true
}

# 磁盘预检：全量构建要 out(≈25G)+ccache(20G)，空间不足时在克隆源码之前就失败，
# 而不是让 make 跑到一半报 ENOSPC（那时前面十几分钟全白费）
need_disk() {
  local need_gb="$1" label="${2:-构建}" avail
  avail=$(df -Pk "$HOME" 2>/dev/null | awk 'NR==2 {printf "%d", $4/1048576}') || avail=""
  if [ -z "${avail:-}" ]; then
    warn "无法读取 $HOME 所在分区剩余空间，跳过磁盘预检"
    return 0
  fi
  if [ "$avail" -lt "$need_gb" ]; then
    die "$label 至少需要 ${need_gb}G 空闲磁盘，当前仅 ${avail}G（$HOME）。先清理 kernel_workspace/common/out 或执行 ccache -C"
  fi
  info "磁盘预检通过：剩余 ${avail}G（要求 ≥${need_gb}G）"
}

apply_patch_file() {
  local src="$1" out="$2" mode="$3" label="$4"
  local log
  if [ ! -f "$GITHUB_WORKSPACE/$src" ]; then
    [[ "$mode" == "strict" ]] && die "$label 源文件缺失: $src"
    warn "$label 源文件缺失，跳过"
    return 0
  fi
  cp "$GITHUB_WORKSPACE/$src" "$out"
  log=$(mktemp)
  if ( cd ./common && patch -p1 -F 3 < "$out" > "$log" 2>&1 ); then
    info "$label 应用成功"
  elif grep -qE "previously applied|Skipping patch" "$log"; then
    warn "$label 已由上游补丁覆盖，跳过（视为成功）"
  elif [[ "$mode" == "strict" ]]; then
    grep -E "FAILED|Hunk" "$log" | head -5 || true
    die "$label 应用失败，中止构建"
  else
    warn "$label 应用失败，继续..."
  fi
  rm -f "$log"
}
