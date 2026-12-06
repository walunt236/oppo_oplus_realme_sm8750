#!/usr/bin/env bash
# 把设备采集的 perf.data 转换成 AutoFDO profile（kernel.afdo），支持多份合并
#
# 用法:
#   scripts/afdo_collect.sh <perf.data> [perf.data2 ...]
#
# 说明:
#   llvm-profgen 只接受带 LBR 的样本，arm64 设备普遍没有，因此改用
#   scripts/perf2afdo.py 直接解析（支持带调用栈的样本，也支持纯 IP 样本）。
#
#   多份输入会按各自样本量加权合并；把同一份传两次即可让它权重翻倍。
#
#   设备采样命令（推荐纯内核态高效采样；DWARF 内联栈由 perf2afdo.py 自动还原，
#   无需 --call-graph fp，体积小 10 倍且零丢包；高负载 8 核下 -f 2000 体积更精简、
#   零丢包且 240 秒即可收齐 150 万～250 万黄金样本）:
#     simpleperf record -e cpu-cycles:k -a -f 2000 --duration 240 -o /data/local/tmp/perf.data
#
# 前提:
#   已用 afdo_mode=generate 构建；vmlinux 自动存到
#   ~/.cache_patches/afdo/vmlinux.latest（必须与采样时的内核同一次构建）
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# 独立执行时也能拿到当前工具链目录名（build.env 是构建参数唯一来源）
# shellcheck source=build.env
if [ -f "$HERE/build.env" ]; then
  . "$HERE/build.env"
  export CLANG_DIR_NAME
fi
AFDO_DIR="${AFDO_DIR:-$HOME/.cache_patches/afdo}"
OUT="$AFDO_DIR/kernel.afdo"
VMLINUX="${AFDO_VMLINUX:-$AFDO_DIR/vmlinux.latest}"

[ $# -ge 1 ] || { echo "用法: $0 <perf.data> [perf.data2 ...]"; exit 1; }
[ -s "$VMLINUX" ] || { echo "[ERROR] 找不到 vmlinux: $VMLINUX"; echo "        先跑一次 afdo_mode=generate 的构建"; exit 1; }

PROFDATA=""
# 优先当前 CLANG_DIR_NAME 对应工具链，保证重采 AutoFDO 与内核构建工具链严格一致
PREFERRED_PROFDATA="$HOME/.toolchains/${CLANG_DIR_NAME:-Clang-19.1.2-20261202}/bin/llvm-profdata"
if [ -x "$PREFERRED_PROFDATA" ]; then
  PROFDATA="$PREFERRED_PROFDATA"
else
  for c in "$HOME"/.toolchains/*/bin/llvm-profdata /opt/toolchains/bin/llvm-profdata; do
    if [ -x "$c" ]; then PROFDATA="$c"; break; fi
  done
fi
[ -n "$PROFDATA" ] || { echo "[ERROR] 找不到 llvm-profdata"; exit 1; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

i=0
PARTS=()
for f in "$@"; do
  [ -f "$f" ] && [ -s "$f" ] || { echo "[ERROR] 找不到 perf.data 或不是普通文件: $f"; exit 1; }
  i=$((i+1))
  echo "[INFO] 转换第 $i 份: $f ($(du -h "$f" | cut -f1))"
  python3 "$HERE/perf2afdo.py" "$f" "$VMLINUX" "$TMP/p$i.afdo"
  PARTS+=("$TMP/p$i.afdo")
done

mkdir -p "$AFDO_DIR"
if [ "$i" -eq 1 ]; then
  cp "$TMP/p1.afdo" "$OUT"
else
  echo "[INFO] 合并 $i 份采样（按样本量加权）"
  "$PROFDATA" merge --sample -o "$OUT" "${PARTS[@]}"
fi

[ -s "$OUT" ] || { echo "[ERROR] profile 生成失败"; exit 1; }
FUNCS=$("$PROFDATA" show -sample "$OUT" 2>/dev/null | grep -c '^Function: ' || true)
FUNCS=${FUNCS:-0}
HASH=$(md5sum "$OUT" | cut -c1-8)
rm -f "$AFDO_DIR/kernel-$HASH.afdo"
cp -f "$AFDO_DIR/kernel.afdo" "$AFDO_DIR/kernel-$HASH.afdo"
echo "[OK] 已安装: $OUT ($(du -h "$OUT" | cut -f1), $FUNCS 个函数, hash=$HASH)"
# 记录 profile 与 vmlinux 的绑定关系，供构建期做一致性校验
NM_BIN="$(dirname "$PROFDATA")/llvm-nm"
if [ -x "$NM_BIN" ]; then
  SYMS_HASH=$("$NM_BIN" --defined-only "$VMLINUX" 2>/dev/null | awk '$2 ~ /^[tT]$/ {print $1, $3}' | md5sum | cut -c1-16)
  {
    echo "vmlinux=$VMLINUX"
    echo "vmlinux_syms=$SYMS_HASH"
    echo "samples=$*"
    echo "generated=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  } > "$AFDO_DIR/kernel.afdo.meta"
  echo "[INFO] 已记录校验信息 (符号表 hash=$SYMS_HASH)"
fi
echo "[NEXT] 派发构建时选择 afdo_mode=use（优先使用这份自采样本）"
