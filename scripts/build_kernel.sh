#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/common.sh"
export AFDO_PROFILE="${AFDO_PROFILE:-}"

# AutoFDO 模式判定（GitHub 注入的 AFDO_GENERATE 是 true/false 字符串）
AFDO_GEN_ONLY=0
case "${AFDO_GENERATE:-}" in
  true|1) AFDO_GEN_ONLY=1 ;;
esac
AFDO_PROFILE_VALID=0
if [ "${AFDO_ENABLE:-false}" = "true" ] && [ "$AFDO_GEN_ONLY" -eq 0 ] \
   && [ -n "${AFDO_PROFILE:-}" ] && [ -s "${AFDO_PROFILE:-}" ]; then
  AFDO_PROFILE_VALID=1
fi
info "AutoFDO 状态: ENABLE=${AFDO_ENABLE:-false} GENERATE=${AFDO_GENERATE:-false} GEN_ONLY=$AFDO_GEN_ONLY PROFILE=${AFDO_PROFILE:-} 有效=$AFDO_PROFILE_VALID"

# 增量编译 mtime 钳制
cd "$GITHUB_WORKSPACE/kernel_workspace/common"
# 指纹必须覆盖所有影响产物内容的输入：OEM HEAD、tracked diff、未跟踪补丁文件内容、
# 工具链目录、AutoFDO profile 哈希、关键开关与构建脚本自身。
PATCH_HASH=$( { \
  git rev-parse HEAD 2>/dev/null || true; \
  git status --porcelain 2>/dev/null; \
  git diff 2>/dev/null; \
  printf '%s|%s|%s|%s|%s|%s|%s\n' \
    "${CLANG_DIR_NAME:-}" "${KSU_TYPE:-}" "${KSUVER:-}" \
    "${O3_SELECTIVE:-true}" "${AFDO_MODE:-off}" "${MEMCOMP_ENABLE:-false}" "${MEMCOMP_COMPRESSOR:-zstd}"; \
  if [ "$AFDO_PROFILE_VALID" -eq 1 ] && [ -f "${AFDO_PROFILE:-}" ]; then md5sum "$AFDO_PROFILE"; fi; \
  if [ -f "$GITHUB_WORKSPACE/other_patch/memcomp/memcomp-overlay.tar.gz" ]; then md5sum "$GITHUB_WORKSPACE/other_patch/memcomp/memcomp-overlay.tar.gz"; fi; \
  md5sum "$GITHUB_WORKSPACE/scripts/build.env" "$GITHUB_WORKSPACE/scripts/build_kernel.sh"; \
  git ls-files --others --exclude-standard -z 2>/dev/null \
    | grep -zv '^out/' \
    | while IFS= read -r -d '' f; do [ -f "$f" ] && md5sum "$f"; done; \
} | md5sum | cut -d' ' -f1 || true )
echo "PATCH_HASH=$PATCH_HASH" >> "$GITHUB_ENV"
STORED=$(cut -d'|' -f1 "$HOME/.cache_patches/build_state" 2>/dev/null || true)
if [[ "$STORED" == "$PATCH_HASH" ]]; then
  info "增量编译：源码指纹与上次成功构建一致，钳制全部跟踪源文件 mtime..."
  git ls-files | xargs -r -P 16 touch -d @1500000000 2>/dev/null || true
  git update-index --refresh 2>/dev/null || true
  info "mtime 钳制完成，make 将只重编被补丁改动的文件"
else
  info "全量模式：源码指纹变化/首次构建/上次构建未成功"
fi

# 构建内核配置
cd "$GITHUB_WORKSPACE/kernel_workspace/common"

load_toolchain_env() {
  export PATH="$HOME/.toolchains/${BT_DIR_NAME:?}/build-tools/bin:$PATH"
  export PATH="$HOME/.toolchains/${CLANG_DIR_NAME:?}/bin:$PATH"
  export PATH="/usr/lib/ccache:$PATH"
}

assert_config() {
  local sym="$1" desc="${2:-$1}"
  grep -q "^${sym}=y" out/.config || die "配置未生效: ${sym}，中止构建"
  info "${desc} 配置生效"
}

load_toolchain_env

if [[ "${CLEAN_BUILD:-false}" == "true" ]]; then
  info "clean_build 开启，删除 out/ 执行全量重建..."
  rm -rf out
fi
rm -f out/build_config.txt

make_defconfig() {
  make -j${BUILD_JOBS} LLVM=1 ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- CC="ccache clang" LD="ld.lld" HOSTLD=ld.lld O=out gki_defconfig
  # KSU 的 preinit 依赖 out/usr/include/linux/unistd.h（Kbuild 用 wildcard 检测）。
  # 显式安装一次 UAPI 头，保证 KSU 的 Kbuild 解析时它已存在。
  make -j${BUILD_JOBS} LLVM=1 ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- \
    CC="ccache clang" LD="ld.lld" HOSTLD=ld.lld O=out headers_install \
    >/dev/null 2>&1 || die "headers_install 失败"
  [ -f out/usr/include/linux/unistd.h ] || die "out/usr/include 未生成，KSU preinit 将不可用"

  # 性能项是否真的落到最终 .config（defconfig 里的 "# ... is not set" 可能被 select）
  for _c in INIT_ON_ALLOC_DEFAULT_ON SHUFFLE_PAGE_ALLOCATOR RANDOMIZE_KSTACK_OFFSET_DEFAULT PER_VMA_LOCK_STATS UBSAN INIT_STACK_ALL_ZERO ARM64_ERRATUM_843419 STACKPROTECTOR_STRONG; do
    if grep -q "^CONFIG_$_c=y" out/.config; then
      warn "$_c 仍为 y：性能优化未生效"
    else
      info "$_c 已关闭"
    fi
  done
}

make_defconfig

CFG_HASH=$(md5sum out/.config | cut -d' ' -f1 || true)
echo "CFG_HASH=$CFG_HASH" >> "$GITHUB_ENV"
STORED_CFG=$(cut -d'|' -f2 "$HOME/.cache_patches/build_state" 2>/dev/null || true)
if [[ "$STORED_CFG" != "$CFG_HASH" ]]; then
  info ".config 与上次成功构建不一致，强制全量重建（避免增量配置陈旧）..."
  rm -rf out
  make_defconfig
  CFG_HASH=$(md5sum out/.config | cut -d' ' -f1 || true)
  echo "CFG_HASH=$CFG_HASH" >> "$GITHUB_ENV"
fi

if [ "${MEMCOMP_ENABLE:-false}" = "true" ]; then
  info "memcomp 启用，跳过 zram 配置断言"
else
if [ -f out/.config ]; then
  if grep -q '^CONFIG_ZRAM_DEF_COMP="lz4"' out/.config && grep -q '^CONFIG_ZRAM_DEF_COMP_LZ4=y' out/.config; then
    info "zram 主算法 lz4（次级 lz4hc 冷数据重压缩）"
  else
    die "zram 主算法未配置为 lz4（当前: $(grep '^CONFIG_ZRAM_DEF_COMP=' out/.config 2>/dev/null || echo 无)）"
  fi
fi

if [ -f out/.config ]; then
  if grep -q '^CONFIG_ZRAM_MEMORY_TRACKING=y' out/.config && grep -q '^CONFIG_ZRAM_TRACK_ENTRY_ACTIME=y' out/.config; then
    info "ZRAM_MEMORY_TRACKING 配置生效 (idle 页重压缩可用)"
  else
    die "ZRAM_MEMORY_TRACKING 配置未生效，中止构建"
  fi
fi
fi

if [ "$AFDO_PROFILE_VALID" -eq 1 ]; then assert_config CONFIG_AUTOFDO_CLANG "AutoFDO (AUTOFDO_CLANG)"; fi
case "${AFDO_GENERATE:-}" in true|1) assert_config CONFIG_AUTOFDO_CLANG "AutoFDO 生成模式" ;; esac
assert_config CONFIG_SECTION_MISMATCH_WARN_ONLY "SECTION_MISMATCH_WARN_ONLY (modpost mismatch 降级警告)"
assert_config CONFIG_LTO_CLANG_THIN "ThinLTO"
assert_config CONFIG_HZ_300 "HZ=300"
assert_config CONFIG_IP_SET "网络功能扩展 (IP_SET)"
# ADIOS / BBRv3 是可选特性：minimal 档会关掉，断言必须跟着开关走
if [[ "${ADIOS_ENABLE:-true}" == "true" ]]; then assert_config CONFIG_MQ_IOSCHED_ADIOS "ADIOS"; fi
if [[ "${BORE_ENABLE:-true}" == "true" ]]; then assert_config CONFIG_SCHED_BORE "BORE"; fi
if [[ "${BBR3_ENABLE:-true}" == "true" ]]; then assert_config CONFIG_TCP_CONG_BBR3 "BBRv3"; fi
assert_config CONFIG_DEFAULT_FQ "默认队列调度器 (fq)"
if [[ "${MEMCOMP_ENABLE:-false}" == "true" ]]; then
  assert_config CONFIG_MEMCOMP "memcomp"
  grep -q '^# CONFIG_ZRAM is not set' out/.config || die "memcomp 需要 CONFIG_ZRAM=n"
  grep -q '^# CONFIG_ZSWAP is not set' out/.config || die "memcomp 需要 CONFIG_ZSWAP=n"
fi
assert_config CONFIG_IOMMU_DEFAULT_DMA_LAZY "IOMMU 延迟刷新模式 (DMA_LAZY)"

# Phase 1A 减负断言：UBSAN 关闭 / 自动栈清零关闭 / KFENCE 静态键零开销
! grep -q '^CONFIG_UBSAN=y' out/.config || die "CONFIG_UBSAN 仍为 y，减负未生效"
assert_config CONFIG_INIT_STACK_NONE "INIT_STACK_NONE (关闭自动栈清零)"
assert_config CONFIG_KFENCE_STATIC_KEYS "KFENCE_STATIC_KEYS (静态键零开销)"
grep -q '^CONFIG_KFENCE_SAMPLE_INTERVAL=0$' out/.config || die "CONFIG_KFENCE_SAMPLE_INTERVAL 未归零"
# Phase 4A：SELinux AVC 拉满 16384 槽生效断言
grep -q '^CONFIG_SECURITY_SELINUX_AVC_HASH_BITS=14$' out/.config || die "CONFIG_SECURITY_SELINUX_AVC_HASH_BITS 未生效（期望 14）"
# Phase 4A：常规栈保护（保留 KMI）+ 关闭非特权 eBPF
assert_config CONFIG_STACKPROTECTOR "STACKPROTECTOR (常规栈保护)"
assert_config CONFIG_STACKPROTECTOR_PER_TASK "STACKPROTECTOR_PER_TASK (KMI 保持)"
! grep -q '^CONFIG_STACKPROTECTOR_STRONG=y' out/.config || die "CONFIG_STACKPROTECTOR_STRONG 仍为 y，栈保护减负未生效"
assert_config CONFIG_BPF_UNPRIV_DEFAULT_OFF "BPF_UNPRIV_DEFAULT_OFF (关闭非特权 eBPF)"


# ABI 保护：task_struct 字段相关选项任何模式都不许关
grep -q '^CONFIG_TASK_IO_ACCOUNTING=y' out/.config || die "ABI 保护：CONFIG_TASK_IO_ACCOUNTING 被关闭，会破坏 task_struct 布局"
grep -q '^CONFIG_TASK_XACCT=y' out/.config || die "ABI 保护：CONFIG_TASK_XACCT 被关闭，会破坏 task_struct 布局"

if [[ "${DIAGNOSIS:-false}" == "true" ]]; then
  cp out/.config out/build_config.txt
  info "诊断模式开启，已导出 build_config.txt，跳过内核编译"
  exit 0
fi

# 选择性 -O3（所有局部 -O3 均受 O3_SELECTIVE 控制，方便 -O2 纯净对照）
if [[ "${O3_SELECTIVE:-true}" == "true" ]]; then
  cd "$GITHUB_WORKSPACE/kernel_workspace/common"
  for TARGET_DIR in lib crypto; do
    if [ -d "$TARGET_DIR" ] && ! grep -q 'polly-vectorizer=stripmine' "$TARGET_DIR/Makefile"; then
      echo 'subdir-ccflags-y += -O3 -mllvm -polly -mllvm -polly-vectorizer=stripmine' >> "$TARGET_DIR/Makefile"
    fi
  done
  info "选择性O3与Polly配置完成"

  # memcomp 核心热路径局部 -O3（不开 Polly）
  if [[ "${MEMCOMP_ENABLE:-false}" == "true" ]] && [ -f mm/Makefile ] && ! grep -q 'CFLAGS_memcomp.o += -O3' mm/Makefile; then
    echo 'CFLAGS_memcomp.o += -O3' >> mm/Makefile
    info "memcomp 核心热路径已启用局部 -O3（不含 Polly）"
  fi

  # ADIOS 调度器热路径局部 -O3（不开 Polly）
  if [[ "${ADIOS_ENABLE:-true}" == "true" ]] && [ -f block/Makefile ] && ! grep -q 'CFLAGS_adios.o += -O3' block/Makefile; then
    echo 'CFLAGS_adios.o += -O3' >> block/Makefile
    info "ADIOS 调度器已启用局部 -O3（不含 Polly）"
  fi

  # BORE 调度器热路径局部 -O3（不开 Polly）
  if [[ "${BORE_ENABLE:-true}" == "true" ]] && [ -f kernel/sched/Makefile ] && ! grep -q 'CFLAGS_bore.o += -O3' kernel/sched/Makefile; then
    echo 'CFLAGS_bore.o += -O3' >> kernel/sched/Makefile
    info "BORE 调度器已启用局部 -O3（不含 Polly）"
  fi

  # Android binder 热路径局部 -O3（不开 Polly）
  if [ -f drivers/android/Makefile ] && ! grep -q 'CFLAGS_binder.o += -O3' drivers/android/Makefile; then
    {
      echo 'CFLAGS_binder.o += -O3'
      echo 'CFLAGS_binder_alloc.o += -O3'
    } >> drivers/android/Makefile
    info "binder 热路径已启用局部 -O3（不含 Polly）"
  fi

  # 调度器核心 fair.c 局部 -O3（不开 Polly）
  if [ -f kernel/sched/Makefile ] && ! grep -q 'CFLAGS_fair.o += -O3' kernel/sched/Makefile; then
    echo 'CFLAGS_fair.o += -O3' >> kernel/sched/Makefile
    info "调度器 fair.c 已启用局部 -O3（不含 Polly）"
  fi

  # BBRv3 拥塞控制热路径局部 -O3（不开 Polly）
  if [[ "${BBR3_ENABLE:-true}" == "true" ]] && [ -f net/ipv4/Makefile ] && ! grep -q 'CFLAGS_tcp_bbr3.o += -O3' net/ipv4/Makefile; then
    echo 'CFLAGS_tcp_bbr3.o += -O3' >> net/ipv4/Makefile
    info "BBRv3 热路径已启用局部 -O3（不含 Polly）"
  fi

  # f2fs 核心热路径局部 -O3（不开 Polly）
  if [ -f fs/f2fs/Makefile ] && ! grep -q 'CFLAGS_data.o += -O3' fs/f2fs/Makefile; then
    {
      echo 'CFLAGS_data.o += -O3'
      echo 'CFLAGS_node.o += -O3'
      echo 'CFLAGS_file.o += -O3'
      echo 'CFLAGS_compress.o += -O3'
    } >> fs/f2fs/Makefile
    info "f2fs 核心热路径已启用局部 -O3（不含 Polly）"
  fi
  # Phase 3：实机 AutoFDO Top 50 纯 C 热路径定向 -O3（均不含 Polly；按 scripts/Makefile.lib
  # 的 CFLAGS_$(target-stem).o 规则，跨目录对象用 basetarget 名，如 ss/avtab.o → CFLAGS_avtab.o）
  # 明确排除：kernel/time/sched_clock.o（noinstr 临界路径）与全部 .S 汇编（clear_page/copy_page/
  # lz4armv8/sha2-ce 等）。

  # SELinux：avc_lookup 7.0k + avtab_search_node 41.3k + cond_compute_av 3.6k 样本
  if [ -f security/selinux/Makefile ] && ! grep -q 'CFLAGS_avc.o += -O3' security/selinux/Makefile; then
    {
      echo 'CFLAGS_avc.o += -O3'
      echo 'CFLAGS_avtab.o += -O3'
      echo 'CFLAGS_conditional.o += -O3'
      echo 'CFLAGS_services.o += -O3'
    } >> security/selinux/Makefile
    info "SELinux avc/avtab/conditional/services 已启用局部 -O3（不含 Polly）"
  fi

  # 调度器核心 core.o（finish_task_switch 243.5k + __schedule 14.2k）
  if [ -f kernel/sched/Makefile ] && ! grep -q 'CFLAGS_core.o += -O3' kernel/sched/Makefile; then
    echo 'CFLAGS_core.o += -O3' >> kernel/sched/Makefile
    info "调度器 core.o 已启用局部 -O3（不含 Polly）"
  fi

  # mm：slub 6.2k + memcontrol 9.7k + memory 5.0k + page_alloc 3.8k 样本
  if [ -f mm/Makefile ] && ! grep -q 'CFLAGS_slub.o += -O3' mm/Makefile; then
    {
      echo 'CFLAGS_slub.o += -O3'
      echo 'CFLAGS_memcontrol.o += -O3'
      echo 'CFLAGS_memory.o += -O3'
      echo 'CFLAGS_page_alloc.o += -O3'
    } >> mm/Makefile
    info "mm slub/memcontrol/memory/page_alloc 已启用局部 -O3（不含 Polly）"
  fi

  # fs：file.o 11.1k（__fget_files/get_unused_fd_flags）+ seq_file.o 9.3k（seq_put_hex_ll）
  if [ -f fs/Makefile ] && ! grep -q 'CFLAGS_file.o += -O3' fs/Makefile; then
    {
      echo 'CFLAGS_file.o += -O3'
      echo 'CFLAGS_seq_file.o += -O3'
    } >> fs/Makefile
    info "fs file/seq_file 已启用局部 -O3（不含 Polly）"
  fi

  # kernel/futex/waitwake.o（futex_wake 3.8k）与 kernel/workqueue.o（queue_work_on 4.1k）
  if [ -f kernel/futex/Makefile ] && ! grep -q 'CFLAGS_waitwake.o += -O3' kernel/futex/Makefile; then
    echo 'CFLAGS_waitwake.o += -O3' >> kernel/futex/Makefile
    info "futex waitwake.o 已启用局部 -O3（不含 Polly）"
  fi
  if [ -f kernel/Makefile ] && ! grep -q 'CFLAGS_workqueue.o += -O3' kernel/Makefile; then
    echo 'CFLAGS_workqueue.o += -O3' >> kernel/Makefile
    info "workqueue.o 已启用局部 -O3（不含 Polly）"
  fi
  # fs/proc/task_mmu.o（smaps_pte_range 等 /proc 扫描热点）
  if [ -f fs/proc/Makefile ] && ! grep -q 'CFLAGS_task_mmu.o += -O3' fs/proc/Makefile; then
    echo 'CFLAGS_task_mmu.o += -O3' >> fs/proc/Makefile
    info "fs/proc task_mmu.o 已启用局部 -O3（不含 Polly）"
  fi
fi

# 编译完整内核镜像
cd "$GITHUB_WORKSPACE"

load_toolchain_env

cd kernel_workspace/common


SOURCE_DATE_EPOCH=$(date +%s)
export SOURCE_DATE_EPOCH
KBUILD_BUILD_TIMESTAMP="$(date -u)"
export KBUILD_BUILD_TIMESTAMP
export KBUILD_BUILD_USER="OnePlus"
export KBUILD_BUILD_HOST="ubuntu-build"

# MLGO 链接期寄存器分配探针：ThinLTO 下 RA 运行在 ld.lld 进程内，模型开关必须
# 传给链接器。用最小 LTO 链接探测当前 lld 是否内置 release 模型；失败则安全降级。
MLGO_PROBE_DIR=$(mktemp -d)
printf 'int add(int a, int b) { return a + b; }\n' > "$MLGO_PROBE_DIR/p.c"
if clang --target=aarch64-linux-gnu -O2 -flto=thin -fuse-ld=lld -nostdlib -shared \
     -Wl,-mllvm=-regalloc-enable-advisor=release \
     -o "$MLGO_PROBE_DIR/p.so" "$MLGO_PROBE_DIR/p.c" 2>"$MLGO_PROBE_DIR/err"; then
  export MLGO_LD_FLAG="-mllvm=-regalloc-enable-advisor=release"
  info "MLGO 神经网络寄存器分配已启用（ThinLTO 链接期）"
else
  export MLGO_LD_FLAG=""
  warn "当前 ld.lld 不支持 MLGO regalloc 模型，跳过（$(head -n 1 "$MLGO_PROBE_DIR/err" 2>/dev/null)）"
fi
rm -rf "$MLGO_PROBE_DIR"

# ThinLTO 链接期 -mllvm 能力探针：这些开关只在 ld.lld 的 LTO 后端生效，
# 逐项探测后汇总到 LTO_LD_FLAGS，由 ld-wrapper 透传给 ld.lld；不支持则跳过。
LTO_LD_FLAGS=""
LTO_PROBE_DIR=$(mktemp -d)
printf 'int add(int a, int b) { return a + b; }\n' > "$LTO_PROBE_DIR/p.c"
lto_probe() {
  local flag="$1" desc="$2"
  if clang --target=aarch64-linux-gnu -O2 -flto=thin -fuse-ld=lld -nostdlib -shared \
       -Wl,"$flag" -o "$LTO_PROBE_DIR/p.so" "$LTO_PROBE_DIR/p.c" 2>"$LTO_PROBE_DIR/err"; then
    LTO_LD_FLAGS="${LTO_LD_FLAGS:+$LTO_LD_FLAGS }$flag"
    info "链接期参数已启用：$desc（$flag）"
  else
    warn "链接期参数不支持，跳过：$desc（$flag）"
  fi
}
lto_probe "-mllvm=-enable-ext-tsp-block-placement=1" "扩展 TSP 基本块布局"
lto_probe "-mllvm=-import-instr-limit=300" "LTO 导入指令上限"
lto_probe "-mllvm=-inline-threshold=300" "内联阈值"
lto_probe "-mllvm=-inlinehint-threshold=500" "内联提示阈值"
lto_probe "-mllvm=-partial-unrolling-threshold=16" "部分循环展开阈值"
lto_probe "-mllvm=-align-all-nofallthru-blocks=5" "基本块对齐"
if [ "$AFDO_PROFILE_VALID" -eq 1 ]; then
  lto_probe "-mllvm=-sample-profile-max-propagate-iterations=300" "AutoFDO 采样传播迭代上限"
  # Kbuild 的 scripts/Makefile.autofdo 已把 --lto-sample-profile 写入 KBUILD_LDFLAGS；
  # 只有检测不到时才在此兜底注入，避免重复传参。
  if ! grep -q -- "--lto-sample-profile" "$GITHUB_WORKSPACE/kernel_workspace/common/scripts/Makefile.autofdo"; then
    LTO_LD_FLAGS="${LTO_LD_FLAGS:+$LTO_LD_FLAGS }--lto-sample-profile=$AFDO_PROFILE"
    info "链接期参数已启用：AutoFDO 采样 profile（--lto-sample-profile=$AFDO_PROFILE）"
  else
    info "链接期参数跳过：--lto-sample-profile（Kbuild 已通过 Makefile.autofdo 传递）"
  fi
fi
rm -rf "$LTO_PROBE_DIR"
export LTO_LD_FLAGS
info "ThinLTO 链接期参数（LTO_LD_FLAGS）：${LTO_LD_FLAGS:-（无）}"

# 按工具链版本隔离 ThinLTO 缓存：换 Clang 时旧 bitcode 缓存不参与复用，避免混用
THINLTO_CACHE="$HOME/.thinlto-cache/${CLANG_DIR_NAME:?}"
mkdir -p "$THINLTO_CACHE"
export THINLTO_CACHE BUILD_JOBS
cat << 'EOF' > ld-wrapper
#!/bin/sh
# shellcheck disable=SC2086
exec ld.lld --thinlto-cache-dir="${THINLTO_CACHE:?}" --thinlto-cache-policy=cache_size_bytes=4g --thinlto-jobs="${BUILD_JOBS:-12}" ${MLGO_LD_FLAG:+$MLGO_LD_FLAG} ${LTO_LD_FLAGS:-} "$@"
EOF
chmod +x ld-wrapper

KCFLAGS_EXTRA="-mcpu=oryon-1 -moutline-atomics -fno-math-errno -fno-strict-aliasing -fno-semantic-interposition"
KCFLAGS_EXTRA+=" -mllvm -enable-misched=true -mllvm -import-instr-limit=300 -falign-functions=32 -falign-loops=32"
# 已移除的激进/实验性 pass（上游曾因 miscompile 关闭，或对内联汇编/中断上下文的寄存器
# 分配不安全）：-enable-gvn-hoist / -enable-loopinterchange / -enable-ipra /
# -enable-phi-of-ops / -enable-dse-partial-store-merging。
KCFLAGS_EXTRA+=" -mllvm -enable-load-pre -mllvm -inline-threshold=300 -mllvm -inlinehint-threshold=500"
KCFLAGS_EXTRA+=" -mllvm -enable-aarch64-lsr-cost-opt -mllvm -enable-aarch64-or-like-select -mllvm -vectorizer-min-trip-count=2"
KCFLAGS_EXTRA+=" -mllvm -unroll-threshold=300 -mllvm -enable-loop-distribute"
# Oryon 特调外挂（对应 LLVM #172422，2025-12-31）：
# 调度模型里 LoopMicroOpBufferSize=0 会让 getUnrollingPreferences() 提前 return，
# 导致运行时 trip count 的循环永不展开。命令行传入 PartialUnrollingThreshold 会走
# 第一个分支、以相同数值 16 绕过该判断，等价于上游把模型值改成 16。
KCFLAGS_EXTRA+=" -mllvm -partial-unrolling-threshold=16"
# 编译期实验批（能力检测，不支持则跳过）
for FLAG in "-mllvm -misched-postra=true" "-mllvm -align-all-nofallthru-blocks=5" "-mllvm -enable-constraint-elimination"; do
  if echo 'int f(int x){return x+1;}' | clang --target=aarch64-linux-gnu -x c - $FLAG -c -o /dev/null >/dev/null 2>&1; then
    KCFLAGS_EXTRA+=" $FLAG"
    info "编译期：启用 $FLAG"
  else
    warn "clang 不支持 $FLAG，跳过"
  fi
done

# 基于 AFDO 画像的机器块布局（ext-TSP），把热块排到一起
KCFLAGS_EXTRA+=" -mllvm -enable-ext-tsp-block-placement=1"

# KSU_NO_PREINIT 兜底已移除：headers_install 后 preinit 会被编译，
# 其符号真实存在，SUSFS 的 exec.c 钩子可以直接链接。

info "核心编译器版本检查："
clang --version | sed -n '1p'
info "链接器版本检查："
ld.lld --version

# AFDO 链接期符号排序已移除：6.6/QCOM 树上最终 vmlinux 链接不稳定，
# 保留 AutoFDO 编译期 profile 优化；链接期排序收益很小，不值得冒构建失败风险。

# 编译器参数官方工具链支持验证
info "编译器参数支持验证（$CLANG_DIR_NAME）:"
if grep -qE "error:|not supported|unknown (argument|target|option|flag|feature)" < <(clang --target=aarch64-linux-gnu -x c -mcpu=oryon-1 -### -c /dev/null 2>&1); then
  echo "  ✗ -mcpu=oryon-1 不被工具链支持！" | tee -a "$LOG_FILE"
  exit 1
else
  echo "  ✓ -mcpu=oryon-1（Oryon 目标）" | tee -a "$LOG_FILE"
fi
if [ "$AFDO_PROFILE_VALID" -eq 1 ]; then
  if grep -qE "error:|not supported|unknown (argument|target|option|flag|feature)" < <(clang --target=aarch64-linux-gnu -x c -fprofile-sample-use="$AFDO_PROFILE" -fprofile-sample-accurate -fdebug-info-for-profiling -mllvm -enable-fs-discriminator=true -mllvm -sample-profile-max-propagate-iterations=300 -### -c /dev/null 2>&1); then
    echo "  ✗ AutoFDO 参数不被工具链支持！" | tee -a "$LOG_FILE"
    exit 1
  else
    echo "  ✓ AutoFDO 全套（-fprofile-sample-use / -fprofile-sample-accurate / -fdebug-info-for-profiling / fs-discriminator / propagate-iterations=300）" | tee -a "$LOG_FILE"
  fi
  if grep -qE "error|unknown|not supported" < <(ld.lld -m aarch64elf --lto-sample-profile="$AFDO_PROFILE" -r -o /dev/null /dev/null 2>&1); then
    echo "  ✗ --lto-sample-profile 不被链接器支持！" | tee -a "$LOG_FILE"
    exit 1
  else
    echo "  ✓ --lto-sample-profile（ThinLTO 链接期二次应用）" | tee -a "$LOG_FILE"
  fi
else
  warn "未提供 AutoFDO profile，本次跳过 AutoFDO 相关优化"
fi
for flag in "-O3" "-falign-functions=32" "-falign-loops=32" "-moutline-atomics" "-fno-semantic-interposition" "-fno-math-errno" "-mllvm -polly"; do
  if grep -qE "error:|not supported|unknown (argument|target|option|flag|feature)" < <(clang --target=aarch64-linux-gnu -x c $flag -### -c /dev/null 2>&1); then
    echo "  ✗ $flag 不被工具链支持！" | tee -a "$LOG_FILE"
  else
    echo "  ✓ $flag" | tee -a "$LOG_FILE"
  fi
done
for m in enable-misched import-instr-limit enable-load-pre inline-threshold inlinehint-threshold enable-aarch64-lsr-cost-opt enable-aarch64-or-like-select vectorizer-min-trip-count unroll-threshold enable-loop-distribute; do
  if grep -qE "error|unknown" < <(echo 'int f(int x){return x+1;}' | clang --target=aarch64-linux-gnu -x c - -fsyntax-only -mllvm -$m=1 2>&1); then
    echo "  ✗ -mllvm -$m 不被工具链支持！" | tee -a "$LOG_FILE"
  else
    echo "  ✓ -mllvm -$m" | tee -a "$LOG_FILE"
  fi
done
if grep -qE "error|unknown" < <(echo 'int f(int x){return x*2;}' | clang --target=aarch64-linux-gnu -x c - -fsyntax-only -mllvm -polly -mllvm -polly-vectorizer=stripmine 2>&1); then
  echo "  ✗ Polly（-mllvm -polly -polly-vectorizer=stripmine）不被工具链支持！" | tee -a "$LOG_FILE"
else
  echo "  ✓ Polly（-mllvm -polly -polly-vectorizer=stripmine）" | tee -a "$LOG_FILE"
fi
info "优化 pass 实际生效验证（工具链 -Rpass 官方日志）:"
if printf '%s\n' 'static int g(int x){return x*3;} int f(int x){return g(x)+1;}' | clang --target=aarch64-linux-gnu -x c - -S -o /dev/null -O3 -mllvm -inline-threshold=300 -Rpass=inline > /tmp/inline_check.log 2>&1 && grep -q "inlined into" /tmp/inline_check.log; then
  echo "  ✓ inline 实际生效（-Rpass=inline: 函数已内联，threshold 参数生效）" | tee -a "$LOG_FILE"
else
  echo "  ✗ inline 未生效！" | tee -a "$LOG_FILE"
fi
if printf '%s\n' 'int f(int *a, int n){int s=0; for(int i=0;i<n;i++) s+=a[i]; return s;}' | clang --target=aarch64-linux-gnu -x c - -S -o /dev/null -O3 -Rpass=loop-vectorize > /tmp/vec_check.log 2>&1 && grep -q "vectorized loop" /tmp/vec_check.log; then
  echo "  ✓ 循环向量化实际生效（-Rpass=loop-vectorize: 已向量化）" | tee -a "$LOG_FILE"
else
  echo "  ✗ 循环向量化未生效！" | tee -a "$LOG_FILE"
fi
if [ "$AFDO_PROFILE_VALID" -eq 1 ]; then
  if printf '%s\n' 'static int g(int x){return x*3;} int f(int x){return g(x)+1;}' | clang --target=aarch64-linux-gnu -x c - -S -o /dev/null -O3 -fprofile-sample-use="$AFDO_PROFILE" -Rpass=inline > /tmp/afdo_inline_check.log 2>&1 && grep -q "inlined into" /tmp/afdo_inline_check.log; then
    echo "  ✓ AutoFDO profile 可解析且编译期加载正常" | tee -a "$LOG_FILE"
  else
    echo "  ✗ AutoFDO profile 加载失败！" | tee -a "$LOG_FILE"
    exit 1
  fi
fi
AFDO_CFLAGS=""
AFDO_MAKE_ARGS=""
if [ "$AFDO_PROFILE_VALID" -eq 1 ]; then
  AFDO_CFLAGS="-fprofile-sample-accurate -mllvm -sample-profile-max-propagate-iterations=300"
  AFDO_MAKE_ARGS="CLANG_AUTOFDO_PROFILE=$AFDO_PROFILE"
fi
# 全局 -O2（内核默认），lib/ 与 crypto/ 的 -O3+Polly 由 O3_SELECTIVE 通过 subdir-ccflags-y 追加，
# 后出现的 -O3 覆盖全局 -O2，选择性优化按设计生效。
make -j${BUILD_JOBS} LLVM=1 ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- CC="ccache clang" LD="$(pwd)/ld-wrapper" HOSTLD=ld.lld O=out KCFLAGS="-O2 -Wno-error $KCFLAGS_EXTRA $AFDO_CFLAGS" $AFDO_MAKE_ARGS Image 2>&1 | tee "$GITHUB_WORKSPACE/ci-kernel-build.log"
assert_ikcfg() {
  grep -q "^${1}=y" <<< "$IKCFG_TEXT" || die "Image 内嵌配置缺少 ${1}，产物配置陈旧，中止"
}
if [ -f out/arch/arm64/boot/Image ]; then
  IKCFG_TEXT=$(perl -e 'open(F,"<",$ARGV[0]); local $/; $d=<F>; close F; $d =~ /IKCFG_ST(.*?)IKCFG_ED/s; open(G,"|-","gzip -dc 2>/dev/null"); print G $1; close G;' out/arch/arm64/boot/Image 2>/dev/null)
  if [ -z "$IKCFG_TEXT" ]; then
    error "Image 内嵌配置数据缺失（IKCFG 提取失败），产物配置陈旧，中止"
    exit 1
  fi
  if [[ "${MEMCOMP_ENABLE:-false}" != "true" ]]; then assert_ikcfg CONFIG_ZRAM_MEMORY_TRACKING; fi
  if [ "$AFDO_PROFILE_VALID" -eq 1 ]; then assert_ikcfg CONFIG_AUTOFDO_CLANG; fi
  assert_ikcfg CONFIG_HZ_300
  if [[ "${BBR3_ENABLE:-true}" == "true" ]]; then assert_ikcfg CONFIG_TCP_CONG_BBR3; fi
  assert_ikcfg CONFIG_IP_SET
  assert_ikcfg CONFIG_LTO_CLANG_THIN
  if [[ "${ADIOS_ENABLE:-true}" == "true" ]]; then assert_ikcfg CONFIG_MQ_IOSCHED_ADIOS; fi
  if [[ "${BORE_ENABLE:-true}" == "true" ]]; then assert_ikcfg CONFIG_SCHED_BORE; fi
  if [[ "${MEMCOMP_ENABLE:-false}" == "true" ]]; then assert_ikcfg CONFIG_MEMCOMP; fi
  assert_ikcfg CONFIG_DEFAULT_FQ
  assert_ikcfg CONFIG_SECTION_MISMATCH_WARN_ONLY
  assert_ikcfg CONFIG_IOMMU_DEFAULT_DMA_LAZY
  assert_ikcfg CONFIG_INIT_STACK_NONE
  assert_ikcfg CONFIG_KFENCE_STATIC_KEYS
  grep -q '^CONFIG_SECURITY_SELINUX_AVC_HASH_BITS=14$' <<< "$IKCFG_TEXT" || die "Image 内嵌配置 SECURITY_SELINUX_AVC_HASH_BITS 非 14，中止"
  assert_ikcfg CONFIG_STACKPROTECTOR
  assert_ikcfg CONFIG_STACKPROTECTOR_PER_TASK
  ! grep -q '^CONFIG_STACKPROTECTOR_STRONG=y' <<< "$IKCFG_TEXT" || die "Image 内嵌配置仍含 STACKPROTECTOR_STRONG=y，中止"
  assert_ikcfg CONFIG_BPF_UNPRIV_DEFAULT_OFF
  ! grep -q '^CONFIG_UBSAN=y' <<< "$IKCFG_TEXT" || die "Image 内嵌配置仍含 CONFIG_UBSAN=y，中止"
  grep -qF "CONFIG_LOCALVERSION=\"${LOCALVER:-}\"" <<< "$IKCFG_TEXT" || die "Image 内嵌 LOCALVERSION 与预期不符（期望 ${LOCALVER:-}），产物配置陈旧，中止"
  info "Image 内嵌配置校验通过"
else
  die "未生成 out/arch/arm64/boot/Image，中止"
fi

# AutoFDO profile 符号匹配率检测：对比本次新编出的 out/vmlinux（而非旧 vmlinux.latest）
if [ "$AFDO_PROFILE_VALID" -eq 1 ] && [ -f out/vmlinux ]; then
  PROFDATA="$HOME/.toolchains/${CLANG_DIR_NAME}/bin/llvm-profdata"
  NM="$HOME/.toolchains/${CLANG_DIR_NAME}/bin/llvm-nm"
  "$PROFDATA" show -sample "$AFDO_PROFILE" 2>/dev/null | grep '^Function: ' | awk '{print $2}' | sed -E 's/:.*$//; s/\.llvm\.[0-9]+$//' | LC_ALL=C sort -u > /tmp/afdo_funcs.txt || true
  "$NM" --defined-only out/vmlinux 2>/dev/null | awk '$2 ~ /^[tT]$/ {print $3}' | sed -E 's/\.llvm\.[0-9]+$//' | LC_ALL=C sort -u > /tmp/vmlinux_funcs.txt || true
  MATCH=$(LC_ALL=C comm -12 /tmp/afdo_funcs.txt /tmp/vmlinux_funcs.txt | wc -l || true)
  TOTAL=$(wc -l < /tmp/afdo_funcs.txt)
  rm -f /tmp/afdo_funcs.txt /tmp/vmlinux_funcs.txt
  if [ "$TOTAL" -gt 0 ]; then
    RATE=$(awk -v m="$MATCH" -v t="$TOTAL" 'BEGIN{printf "%.1f", m*100/t}')
    info "AutoFDO profile 符号匹配率: $RATE% ($MATCH/$TOTAL)"
    if awk -v r="$RATE" 'BEGIN{exit !(r < 50)}'; then
      warn "profile 匹配率 <50%——内核已演进，建议重新采样重建 profile"
    fi
  fi
fi

if [ "$AFDO_GEN_ONLY" -eq 1 ]; then
  AFDO_DIR="$HOME/.cache_patches/afdo"
  mkdir -p "$AFDO_DIR"
  SNAP="$AFDO_DIR/vmlinux-$(date +%Y%m%d-%H%M)"
  cp out/vmlinux "$SNAP"
  ln -sf "$(basename "$SNAP")" "$AFDO_DIR/vmlinux.latest"
  # 快照轮转：只保留最新 2 份 vmlinux-YYYYMMDD-HHMM，避免长期累积撑爆磁盘
  # （不匹配 vmlinux.latest 软链，也不匹配 kernel.afdo / kernel.afdo.meta）
  OLD_SNAPS=$(ls -1t "$AFDO_DIR"/vmlinux-[0-9]* 2>/dev/null | tail -n +3 || true)
  if [ -n "$OLD_SNAPS" ]; then
    echo "$OLD_SNAPS" | xargs -r rm -f
    info "已清理旧 AFDO vmlinux 快照 $(echo "$OLD_SNAPS" | wc -l) 份（保留最新 2 份）"
  fi
  info "可采样 vmlinux 已保存: $SNAP ($(du -h "$SNAP" | cut -f1))"
  info "vmlinux 指纹: $(md5sum "$SNAP" | cut -c1-16)"
  info "采样并转换后，用 afdo_mode=use 重建"
fi

info "内核镜像编译完成"
# zram 调优版本标记校验：缺失说明增量构建复用了旧目标文件
if [ "${MEMCOMP_ENABLE:-false}" = "true" ]; then
  info "memcomp 启用，跳过 zram 调优标记校验"
elif [ -n "${ZRAM_TUNE_REV:-}" ] && [ -f out/vmlinux ]; then
  if grep -aq "$ZRAM_TUNE_REV" out/vmlinux; then
    info "zram 调优标记校验通过（$ZRAM_TUNE_REV）"
  else
    die "zram 调优未编入内核（$ZRAM_TUNE_REV 缺失，疑似增量构建复用了旧目标文件）"
  fi
fi
# 结构体布局（若环境有 pahole）
if command -v pahole >/dev/null 2>&1 && [ -f out/vmlinux ]; then
  info "sched_entity: $(pahole -C sched_entity out/vmlinux 2>/dev/null | head -2 | tr '\n' ' ')"
fi
if grep -q "_lz4_decompress_asm" < <(nm out/vmlinux 2>/dev/null); then
  info "_lz4_decompress_asm 符号校验通过"
else
  warn "_lz4_decompress_asm 符号未找到"
fi

grep "CONFIG_IP6_NF_NAT" out/.config 2>/dev/null || echo "CONFIG_IP6_NF_NAT: not set"
ccache --show-stats

if [[ -n "${PATCH_HASH:-}" ]] && [[ -n "${CFG_HASH:-}" ]]; then
  mkdir -p "$HOME/.cache_patches"
  printf '%s|%s' "$PATCH_HASH" "$CFG_HASH" > "$HOME/.cache_patches/build_state"
  info "增量指纹+配置哈希已记录，下次相同状态将增量编译"
fi
