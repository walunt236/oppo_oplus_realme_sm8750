#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/common.sh"

cd "$GITHUB_WORKSPACE/kernel_workspace"
DCFG="./common/arch/arm64/configs/gki_defconfig"

if [[ "${SUSFS_ENABLE:-false}" == "true" && "${KSU_TYPE:-none}" != "none" ]]; then
  cat "$GITHUB_WORKSPACE/configs/features/ksu_susfs.config" >> "$DCFG"
else
  echo "CONFIG_KSU_SUSFS=n" >> "$DCFG"
fi

if [[ "${KSU_TYPE:-none}" != "none" ]]; then
  echo "CONFIG_KSU=y" >> "$DCFG"
else
  echo "CONFIG_KSU=n" >> "$DCFG"
fi

cat "$GITHUB_WORKSPACE/configs/features/tmpfs.config" >> "$DCFG"

if [[ "${LZ4KD_ENABLE:-true}" == "true" ]]; then
  cat "$GITHUB_WORKSPACE/configs/features/lz4kd.config" >> "$DCFG"
fi

if [[ "${MEMCOMP_ENABLE:-false}" == "true" ]]; then
  cat "$GITHUB_WORKSPACE/configs/features/memcomp.config" >> "$DCFG"
  # 同步 Kconfig 默认压缩算法，避免 /proc/config.gz 与 cmdline 不一致
  sed -i '/^CONFIG_MEMCOMP_DEFAULT_COMPRESSOR=/d' "$DCFG"
  echo "CONFIG_MEMCOMP_DEFAULT_COMPRESSOR=\"${MEMCOMP_COMPRESSOR:-zstd}\"" >> "$DCFG"
  # memcomp 与 zram/zswap 互斥，强制关闭
  sed -i -E '/^CONFIG_ZRAM/d;/^CONFIG_ZSWAP/d;/^# CONFIG_ZRAM/d;/^# CONFIG_ZSWAP/d' "$DCFG"
  echo "# CONFIG_ZRAM is not set" >> "$DCFG"
  echo "# CONFIG_ZSWAP is not set" >> "$DCFG"
  info "memcomp 已启用（compressor=${MEMCOMP_COMPRESSOR:-zstd}，ZRAM/ZSWAP 强制关闭）"
else
  cat "$GITHUB_WORKSPACE/configs/features/zram.config" >> "$DCFG"
fi
cat "$GITHUB_WORKSPACE/configs/features/zsmalloc_chain.config" >> "$DCFG"


echo "CONFIG_CC_OPTIMIZE_FOR_PERFORMANCE=y" >> "$DCFG"
# sched_ext：本树不可用（kernel/sched/Makefile 未编 ext.o，task_struct 缺 sched_ext_entity），
# 固定关闭。原 SCHED_EXT_ENABLE 分支已移除（api接口从未在 workflow 暴露，且开启只会编译失败）。
sed -i '/^CONFIG_SCHED_CLASS_EXT/d' "$DCFG"
echo "# CONFIG_SCHED_CLASS_EXT is not set" >> "$DCFG"
# ARM64 cluster 调度：让 EAS 感知多 cluster 拓扑（默认选项，纯拓扑感知）
echo "CONFIG_SCHED_CLUSTER=y" >> "$DCFG"
# （已移除无效的 check_defconfig 删除动作：本流水线不调用 build/build.sh，该校验从未执行）
sed -i '/^CONFIG_HEADERS_INSTALL/d' "$DCFG"
echo "CONFIG_HEADERS_INSTALL=y" >> "$DCFG"
# KSU preinit 需要 out/usr/include（Kbuild 用 wildcard 检测），必须保留
if [ "${AFDO_ENABLE:-false}" = "true" ]; then
  echo "CONFIG_AUTOFDO_CLANG=y" >> "$DCFG"
  info "AutoFDO 构建已启用（CONFIG_AUTOFDO_CLANG=y）"
else
  info "AutoFDO 未启用，跳过 CONFIG_AUTOFDO_CLANG"
fi
echo "CONFIG_SECTION_MISMATCH_WARN_ONLY=y" >> "$DCFG"

cat "$GITHUB_WORKSPACE/configs/features/misc_toggles.config" >> "$DCFG"

cat "$GITHUB_WORKSPACE/configs/features/kernel_tunables.config" >> "$DCFG"

if [[ "${RCU_NOCB_ENABLE:-true}" == "true" ]]; then
  info "开启 RCU_NOCB_CPU..."
  cat "$GITHUB_WORKSPACE/configs/features/rcu.config" >> "$DCFG"
  info "RCU_LAZY 默认启用"
fi

cat "$GITHUB_WORKSPACE/configs/features/namespaces.config" >> "$DCFG"

info "配置 KUnit 与关闭 UBSAN..."
grep -q "CFLAGS_configs.o := -D__IKCFG_BUILD" ./common/kernel/Makefile || \
  echo 'CFLAGS_configs.o := -D__IKCFG_BUILD_$(shell date +%s)' >> ./common/kernel/Makefile
grep -q "CFLAGS_REMOVE_configs.o" ./common/kernel/Makefile || \
  echo 'CFLAGS_REMOVE_configs.o := -flto=thin -fsplit-lto-unit' >> ./common/kernel/Makefile

if [[ "${MEMCOMP_ENABLE:-false}" != "true" ]]; then
  apply_patch_file "other_patch/zram/zram_recomp_default.patch" /tmp/zram_recomp.patch strict "zram 多级压缩补丁"
  # zram 源码级调整：开机首次 disksize 不低于 6GB + 重压缩按绝对占用判断
  if [ -f ./common/drivers/block/zram/zram_drv.c ]; then
    python3 "$GITHUB_WORKSPACE/scripts/zram_src_tune.py" ./common/drivers/block/zram/zram_drv.c || \
      warn "zram 源码调整失败（不影响构建，行为保持上游）"
  fi
else
  info "memcomp 已启用，跳过 zram 补丁与源码调优"
fi
apply_patch_file "other_patch/damon/damon_reclaim_defaults.patch" /tmp/damon_reclaim.patch strict "DAMON_RECLAIM 默认参数补丁"

# Phase 1A：先清掉 gki_defconfig 里与减负片段冲突的旧项，避免 Kconfig 顺序歧义
sed -i -e '/^CONFIG_UBSAN/d' \
       -e '/^CONFIG_INIT_STACK_ALL_ZERO=/d' \
       -e '/^CONFIG_INIT_STACK_ALL_PATTERN=/d' \
       -e '/^CONFIG_KFENCE_SAMPLE_INTERVAL=/d' \
       -e '/^CONFIG_KFENCE_STATIC_KEYS=/d' \
       -e '/^CONFIG_SECURITY_SELINUX_AVC_HASH_BITS=/d' \
       -e '/^CONFIG_STACKPROTECTOR_STRONG=/d' \
       -e '/^# CONFIG_BPF_UNPRIV_DEFAULT_OFF is not set/d' \
       -e '/^CONFIG_BPF_UNPRIV_DEFAULT_OFF=/d' "$DCFG"
cat "$GITHUB_WORKSPACE/configs/features/ubsan_oem.config" >> "$DCFG"

# cmdline 注入：必须插在 arch/arm64/kernel/setup.c 的 parse_early_param() 之前，
# 否则 kasan=off / init_on_alloc=0 / skew_tick=0 / loglevel=3 / random.trust_cpu=on 等
# early_param 会因 parse_early_param() 的一次性 done 守卫而被静默忽略。
info "对 arch/arm64/kernel/setup.c 注入 cmdline..."
cd common
TARGET_SETUP="arch/arm64/kernel/setup.c"

if [ ! -f "$TARGET_SETUP" ]; then
  error "无法定位架构入口文件 $TARGET_SETUP"
  exit 1
fi

# memcomp 模式下把 THP 初值设为 never：开机早期（service.sh 落地之前约 20s）不让任何
# 进程拿到大 folio，规避 mTHP × UFFDIO_MOVE 的已知缺陷；非 memcomp 模式维持 madvise，
# 启动后由用户态 service.sh 按需切换。
THP_MODE="madvise"
MEMCOMP_CMDLINE=""
MEMCOMP_DESC=""
if [[ "${MEMCOMP_ENABLE:-false}" == "true" ]]; then
  THP_MODE="never"
  MEMCOMP_CMDLINE=" memcomp.pool_pct=25 memcomp.compressor=${MEMCOMP_COMPRESSOR:-zstd}"
  MEMCOMP_DESC=", memcomp.pool_pct=25, compressor=${MEMCOMP_COMPRESSOR:-zstd}"
fi
BOOT_CMDLINE_EXTRA=" schedstats=disable panic=30 page_alloc.shuffle=0 cryptomgr.notests rcutree.blimit=1024 workqueue.power_efficient=1 skew_tick=0 random.trust_cpu=on kfence.sample_interval=0 loglevel=3 transparent_hugepage=${THP_MODE} kasan=off init_on_alloc=0${MEMCOMP_CMDLINE}"

# 幂等替换：重复执行时先移除旧注入行再按当前参数重新插入
sed -i '/strlcat(boot_command_line, /d' "$TARGET_SETUP"
sed -i "/parse_early_param();/i \\	strlcat(boot_command_line, \"${BOOT_CMDLINE_EXTRA}\", COMMAND_LINE_SIZE);" "$TARGET_SETUP"

if grep -q "strlcat(boot_command_line," "$TARGET_SETUP"; then
  info "cmdline 注入成功（parse_early_param 前，transparent_hugepage=${THP_MODE}${MEMCOMP_DESC}）"
else
  error "cmdline 注入失败（未命中 parse_early_param 锚点）"
  exit 1
fi

# 网络功能增强
cd "$GITHUB_WORKSPACE/kernel_workspace"
cat "$GITHUB_WORKSPACE/configs/features/netfilter.config" >> "$DCFG"

# Droidspaces 配置块
if [[ "${DROIDSPACES_ENABLE:-false}" != "false" ]]; then
  cat "$GITHUB_WORKSPACE/configs/features/droidspaces.config" >> "$DCFG"
  if [[ "${DROIDSPACES_ENABLE:-false}" == "extend" ]]; then
    cat "$GITHUB_WORKSPACE/configs/features/droidspaces_extend.config" >> "$DCFG"
  fi
fi

# ADIOS 配置块（ADIOS_ENABLE=false 时不注入）
if [[ "${ADIOS_ENABLE:-true}" == "true" ]]; then
  cd "$GITHUB_WORKSPACE/kernel_workspace"
  cat "$GITHUB_WORKSPACE/configs/features/adios.config" >> "$DCFG"
fi

# 版本固化
cd "$GITHUB_WORKSPACE/kernel_workspace"
echo "CONFIG_LOCALVERSION_AUTO=y" >> ./common/arch/arm64/configs/gki_defconfig

LOCALVER="-${KERNEL_SUFFIX:-$KERNEL_SUFFIX_DEFAULT}"
echo "LOCALVER=$LOCALVER" >> "$GITHUB_ENV"

sed -i '/^CONFIG_LOCALVERSION=/d' ./common/arch/arm64/configs/gki_defconfig
echo "CONFIG_LOCALVERSION=\"${LOCALVER}\"" >> ./common/arch/arm64/configs/gki_defconfig

# HZ=300
info "启用 HZ=300..."
cd "$GITHUB_WORKSPACE/kernel_workspace"
cat "$GITHUB_WORKSPACE/configs/features/hz300.config" >> "$DCFG"

# per-VMA lock 统计只影响 /proc 统计，热路径无收益，默认关闭
sed -i '/CONFIG_PER_VMA_LOCK_STATS/d' ./common/arch/arm64/configs/gki_defconfig
echo "# CONFIG_PER_VMA_LOCK_STATS is not set" >> ./common/arch/arm64/configs/gki_defconfig

cat "$GITHUB_WORKSPACE/configs/features/perf_toggles.config" >> "$DCFG"
# BORE 配置（BORE_ENABLE=true 时注入，与 workflow 默认值对齐）
if [[ "${BORE_ENABLE:-true}" == "true" ]]; then
  cat "$GITHUB_WORKSPACE/configs/features/bore.config" >> "$DCFG"
fi

# memcomp 最终互斥：misc_toggles 等后续配置可能重新打开 zram
if [ "${MEMCOMP_ENABLE:-false}" = "true" ]; then
  sed -i -E '/^CONFIG_ZRAM/d;/^CONFIG_ZSWAP/d;/^# CONFIG_ZRAM/d;/^# CONFIG_ZSWAP/d' "$DCFG"
  echo "# CONFIG_ZRAM is not set" >> "$DCFG"
  echo "# CONFIG_ZSWAP is not set" >> "$DCFG"
fi
