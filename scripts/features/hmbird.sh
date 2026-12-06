#!/usr/bin/env bash
# HMBIRD 模块：Overwriter / Hmbird Defconfig / 11 个内存与 IO 补丁 / mm 依赖补丁
# 来源：scripts/apply_patches.sh 原第 87-152 行（原样搬迁）
# 开关：无（原块始终执行）
set -euo pipefail

WS="${GITHUB_WORKSPACE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export GITHUB_WORKSPACE="$WS"
source "$WS/scripts/common.sh"

# 预取阶段由主脚本完成；独立运行时使用与主脚本一致的默认值
WILD_DIR="${WILD_DIR:-$HOME/.cache_patches/wild_patches}"

# ---- 原块开始（apply_patches.sh 原第 87-152 行，原样搬迁，勿改） ----
# 风驰引擎已移除（它是对 sched_ext 的魔改替换；而 sched_ext 在 6.6 QCOM 树上不可用：
# ext.o 已从 Makefile 移除且 task_struct 缺 sched_ext_entity）。以下为 HMBIRD 的内存/IO 调优补丁。
cd "$GITHUB_WORKSPACE/kernel_workspace"
cd common

info "注入 Overwriter 补丁..."
OVERWRITER_PATCH=$(find_latest "$WILD_DIR/oneplus/hmbird/" "overwriter.patch")
if [ -z "$OVERWRITER_PATCH" ]; then
  warn "oneplus/hmbird 未找到 overwriter.patch，开始全仓搜索..."
  OVERWRITER_PATCH=$(find_latest "$WILD_DIR" "overwriter.patch")
fi
if [ -z "$OVERWRITER_PATCH" ]; then
  error "Overwriter 补丁未找到"
  exit 1
fi
tr -d '\r' < "$OVERWRITER_PATCH" > /tmp/overwriter.patch
patch -p1 -F 3 -f < /tmp/overwriter.patch || {
  error "Overwriter 补丁应用失败"
  exit 1
}
rm -f /tmp/overwriter.patch

if [ -f "./drivers/of/overwriter/overwrite_configs/convert_configs.sh" ]; then
  chmod +x ./drivers/of/overwriter/overwrite_configs/convert_configs.sh
fi

info "固化 Hmbird Defconfig..."
HMBIRD_CFG=$(find_latest "$WILD_DIR/oneplus/hmbird/" "hmbird_config.patch")
if [ -z "$HMBIRD_CFG" ]; then
  warn "oneplus/hmbird 未找到 hmbird_config.patch，开始全仓搜索..."
  HMBIRD_CFG=$(find_latest "$WILD_DIR" "hmbird_config.patch")
fi
if [ -z "$HMBIRD_CFG" ]; then
  error "Hmbird Defconfig 补丁未找到"
  exit 1
fi
tr -d '\r' < "$HMBIRD_CFG" > /tmp/hmbird_config.patch
patch -p1 -F 3 -f < /tmp/hmbird_config.patch || {
  error "Hmbird Defconfig 补丁应用失败"
  exit 1
}
rm -f /tmp/hmbird_config.patch

# disable_cache_hot_buddy 已移除：vendor 6.6.143 的 CACHE_HOT_BUDDY 默认就是 true，
# 该补丁改成 false 后又会 sched.sh 的 sed 改回 true（净效果 = 无操作），故不再应用。
# optimise_memcmp 已移除：该补丁把 ARM optimized-routines 的用户态 memcmp 搬进内核，
# 大输入路径直接使用 q0–q5 / eor v* / umaxp / fmov (SIMD)，且没有 kernel_neon_begin()
# 保护，会破坏当前任务的用户态 FPSIMD 寄存器（表现为用户态堆/指针 tag 损坏、随机崩溃
# 与软重启失败）。Linux 上游 memcmp.S 至今保持 GPR-only，回归 vendor 版本。
# force_tcp_nodelay 已移除：补丁在 do_tcp_setsockopt() 里无条件执行
# optname=TCP_NODELAY，劫持所有 IPPROTO_TCP 的 setsockopt —— 其它选项（TCP_MAXSEG/
# TCP_KEEPIDLE/TCP_USER_TIMEOUT/TCP_CONGESTION 等）被静默忽略，且对全部 socket 强制
# 关闭 Nagle，属于改变内核网络语义的 hack，弊大于利。
# f2fs_reduce_congestion / f2fs_enlarge_min_fsync_blocks / reduce_gc_thread_sleep_time
# 已由 scripts/features/f2fs.sh 的 other_patch/f2fs/f2fs_gc_tuning.patch 统一管理
# （拥塞 20→6ms、min_fsync_blocks 8→20、urgent sleep 500→50ms），此处不再重复应用。
# 已剔除 9 个死代码/副作用/存在 bug 的 WildKernels 小补丁：
#   - int_sqrt（x >= 2^62 数学错误 + 慢于 arm64 clz）
#   - optimized_mem_operations（arm64 死代码 + 越界读历史 bug）
#   - file_struct_8bytes_align（64 位 arm64 空跑却碰 KMI 结构体）
#   - mem_opt_prefetch（2015 流式预取冲突 Oryon 硬件预取）
#   - increase_ext4_default_commit_age（5s->30s 扩大断电丢数据窗口）
#   - increase_sk_mem_packets（默认 socket 缓冲 4 倍膨胀）
#   - minimise_wakeup_time（已过期闹钟符号下溢可导致 49.7 天唤醒锁）
#   - reduce_freeze_timeout（1s 冻结超时 + 破坏 sysfs 写入语义）
#   - silence_system_logspam（无视日志级别吞掉 healthd/logd/dashd 关键故障日志）
# 仅保留 2 个无副作用小补丁（固化于 other_patch/wild/）。
for p in reduce_cache_pressure silence_irq_cpu_logspam; do
  if patch -p1 --forward -f < "$GITHUB_WORKSPACE/other_patch/wild/$p.patch" > "/tmp/hmbird_${p}.log" 2>&1; then
    info "[HMBIRD] 已应用 $p"
  else
    warn "[HMBIRD] $p 应用失败或已存在，跳过（明细 /tmp/hmbird_${p}.log）"
  fi
done
# EnablePOLLY.patch 已移除：它给顶级 Makefile 全内核强开 Polly（-fvectorize -funroll-loops
# -mllvm -polly-invariant-load-hoisting / -polly-loopfusion-greedy 等），架空了 O3_SELECTIVE
# 只优化 lib/、crypto/ 的设计，也是升级 Clang 版本的风险源。Polly 现仅由
# build_kernel.sh 的 O3_SELECTIVE 在 lib/ 与 crypto/ 局部启用。

# mm_kvmalloc / mm_slab：2026-11-27 的 #59 构建（移除这两个补丁）在真机上卡开机，
# 回滚后正常。后续定位 #59 卡开机根因不在 mm_slab，而是当时同时关闭 UBSAN_TRAP 触发
# include/linux/sched.h:1205 的 in_ubsan 字段，改变了 task_struct KMI 布局。
# Phase 1B 单变量解绑：只停用 mm_slab（消除 SLAB_HWCACHE_ALIGN 对 anon_vma_chain /
# vmap_area / anon_vma 等对象的 64B/128B 强制对齐膨胀，释放小对象 Slab 内存）；
# mm_kvmalloc 保持原样不动以做严格单变量验证。mm_slab.patch 暂留 other_patch/mm/
# （方便实机异常时秒回滚，待 Phase 1B 实机稳态后再彻底删除）。
f_="$GITHUB_WORKSPACE/other_patch/mm/mm_kvmalloc.patch"
if [ -f "$f_" ]; then
  if patch -p1 --forward -f < "$f_" >/dev/null 2>&1; then
    info "[HMBIRD] 已应用 mm_kvmalloc（vendor 依赖，保持不动）"
  else
    warn "[HMBIRD] mm_kvmalloc 未应用（可能已存在）"
  fi
else
  warn "[HMBIRD] 缺少 $f_，跳过 mm_kvmalloc"
fi
grep -q 'kmalloc_flags &= ~__GFP_DIRECT_RECLAIM' mm/util.c && info "[HMBIRD] mm_kvmalloc 校验通过" || warn "[HMBIRD] mm_kvmalloc 未生效"

# ---- 原块结束 ----
