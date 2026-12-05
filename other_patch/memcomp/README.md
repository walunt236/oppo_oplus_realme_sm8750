# memcomp 6.6.143 实验分支

实验开关：

    MEMCOMP_ENABLE=true

源码 overlay：

    other_patch/memcomp/memcomp-overlay.tar.gz

## 当前状态

已打通匿名页回收压缩路径，QEMU 压力测试通过：

- CONFIG_MEMCOMP=y
- CONFIG_LRU_GEN=y / ENABLED=y
- CONFIG_ZRAM=n
- CONFIG_ZSWAP=n

测试前：

    0 0 0

压力中：

    373854208 3275060 4444160

无 Bad swap、无 WARNING、无 OOM、无 panic。

## 对照结果

同配置、同压力、同 init：

无 memcomp：

    Out of memory: Killed process (memhog)

有 memcomp：

    memhog touched 1400 MB in 4351.3 ms
    memcomp stat = 373854208 3275060 4444160
    MemFree ~908 MB
    无 OOM/WARNING/panic

说明 memcomp 在压力下能压缩匿名页并避免 OOM。
测试使用了人为高 watermark，且大部分是零页，压缩比不代表真实负载。

## Pool guard（防止撞墙，2026-11-27）

轻量版没有 writeback，压缩块是页面唯一副本，池子只涨不缩，涨到 OOM 时内核
OOM killer 会挑最大的进程（通常是 system_server）。这里给池子加上限，并把
压力信号交还给标准的 PSI：

- 池子物理占用超过 `memcomp.pool_pct`（默认 20% 总内存，`0` 关闭；
  `memcomp.pool_bytes=` 可给绝对字节数）后，`memcomp_available()` 返回 false：
  新的匿名页不再压缩，回收回退到普通路径，压力通过 `/proc/pressure/memory`
  暴露给 lmkd，由它提前杀后台，而不是等分配失败。
- 回落到上限的 90% 以下才恢复压缩（迟滞，避免抖动）。
- 另有**空闲内存闸门**：可用内存（MemAvailable）低于 RAM 的 6% 时停止准入，回到 10% 以上才恢复；
  注意用的是 MemAvailable 不是 MemFree：安卓会故意把空闲页压到接近 0（页缓存），
  用 MemFree 会导致开机就永远停压（真机实测踩过）。
  它属于“有上限模式”，`pool_limit=off` 时关闭（保持旧行为，便于做对照）。
- 压缩等待（异步 payload 完成、压缩上下文获取）记入 `psi_memstall`，
  PSI 因此反映 memcomp 的真实阻塞代价。
- 观测：`cat /sys/kernel/mm/memcomp/pool` → `limit used over hits compact_runs compact_freed_pages`。
- 池子在「上限的 25% 以上且未超限」时，每 ≥15 秒做一次 `zs_compact()`：
  只回收 zsmalloc 不再需要的空闲页，不回收 payload，用来抵消“同样存储量、物理占用随 uptime 增长”的碎片化。
- 运行时可调：`echo <bytes> > /sys/kernel/mm/memcomp/pool_limit`，
  `echo off > .../pool_limit` 彻底关闭（改回 `memcomp.pool_pct` 需要重启）。

注意：这是 Android 侧的适配策略，不是上游 memcomp 的接口；上游化时应该拆掉。

## 无 swap 完整版（2026-11-27）

四层策略，全部只影响“压缩准入”，不碰数据路径（写回/读回/swapoff 一行都没搬）：

| 层 | 机制 | 开关 | 观测 |
|---|---|---|---|
| 1 | 池物理上限（默认 20% RAM，迟滞 90% 恢复） | `memcomp.pool_pct=` / `pool_limit` sysfs | `status: limit_bytes/used_bytes` |
| 2 | 空闲内存闸门（**MemAvailable** <6% 停，>10% 恢复） | `free_guard` sysfs（"6 10"）；`pool_limit=off` 时一并关闭 | `status: over` |
| 3 | PSI 记账（压缩等待计入 `psi_memstall`） | 无（始终） | `/proc/pressure/memory` |
| 4 | `zs_compact` 周期整理（≥25% 上限，每 ≥15s） | 随层 1 | `status: compact_runs/compact_freed_pages` |

一次刷机收集数据：

```bash
adb push other_patch/memcomp/device/memcomp_sample.sh /data/local/tmp/
adb shell su -c 'nohup sh /data/local/tmp/memcomp_sample.sh /data/local/tmp/memcomp.csv 60 >/dev/null 2>&1 &'
# 7 天后
adb pull /data/local/tmp/memcomp.csv
```

判读：`over=1` 且 `limit_hits` 增长说明池子真的到顶；`psi_some10` 抬头说明
压力被看见；`swapfree` 应恒为 0（无 swap）；没有 `pool limit reached` 之外的
内核告警才算通过。

未做（有意）：per-memcg 份额（需要 Android cgroup 契约，先验证池上限效果）、
老化重压缩（默认压缩器已是 zstd，内核 crypto 接口不给级别，收益小风险大）。

## zap_pte_range 私有 CoW 页静默丢失修复（2026-12-01）

真机长时运行偶发原生崩溃（`system_server` `InputDispatcher` `__next_prime overflow`、
`com.oplus.notificationmanager` `ClassLinker::AddImageSpace` 空指针），`dmesg` 无报错且
`memcomp` 池未超限。

根因：`mm/memory.c` 的 `zap_pte_range()` 在 `is_memcomp_entry(entry)` 分支漏掉
`if (!should_zap_cows(details)) continue;`。当 `MAP_PRIVATE` 映射文件（`.art`/`.oat`/`.so`）
触发 `even_cows=0` 清理时，已被 `memcomp` 压缩的私有 CoW 匿名页被越权清空，
后续访问静默回退为未初始化原始页或零页。已补齐 `should_zap_cows(details)` 检查。

## 池上限迟滞（2026-12-03）

`memcomp_pool_guard()` 原来只有 `used >= limit` 一个判定：池子物理占用贴着上限时，
每秒一次的 guard 会在 100% 附近来回切换，`limit_hits` 持续递增、`dmesg` 反复打印
`pool limit reached`。补上与空闲闸门同风格的迟滞：

- 新增 `MEMCOMP_POOL_RESUME_PCT`（90）：一旦判定"超限"，要等池子回落到上限的
  90% 以下才恢复准入，避免边缘抖动。
- 新增独立状态位 `memcomp_pool_over_bytes`；对外语义不变，`over` 仍是
  `over_bytes || low_free`。
- `limit_hits` 与日志改为**上升沿**触发（`over_bytes && !prev_over_bytes`），
  90%–100% 区间不再重复计数/刷屏。
- `pool_limit` 写入且 memcomp 未启用时，同时复位 `memcomp_pool_over` 与
  `memcomp_pool_over_bytes`。

验收：`tar -tzf` 条目结构与之前一致（52 个文件、无目录条目），逐文件解包比对
只有 `mm/memcomp.c` 有差异。

## staging 快路径放开 lz4-generic（2026-12-05）

超前台直接回收（DIRECT reclaim + 单页 + MUST_SUCCEED）的 staging 快路径原先硬编码只允许
`zstd-generic`（`memcomp_driver_is_zstd()`）。实测 `crypto/lz4.c` 的
`__lz4_compress_crypto()` 只调用 `LZ4_compress_default(src, dst, slen, *dlen, ctx->lz4_comp_mem)`：
工作集在 transform 初始化时预分配，压缩调用内无分配、无阻塞，因此把判定改为
`memcomp_driver_supports_staging()`，同时允许 `zstd-generic` 与 `lz4-generic`。
lz4 模式下同样走单页前台直接回收 staging 快路径，其它驱动/上下文行为不变。

验收：tar 仍为 52 条目、顺序不变；逐文件比对仅 `mm/memcomp.c` 有差异。

## mTHP × UFFDIO_MOVE：已知缺陷与当前处理（2026-11-27）

症状：ART 在 64KB mTHP 的堆上做非对齐 UFFDIO_MOVE 时，偶发 EEXIST / 目的页
变成零页。根因在 OnePlus 6.6 的 mTHP/PTE 核心（不是 contpte，也不是 UFFD move
本身），已尝试 UFFD 层单页独占/双 PMD/相邻 VMA/拆分重试、mTHP 层关 CONTPTE 与
两阶段拆分、以及 6.12 整段回移，全部卡在非对齐地址。

当前处理：
- 规避：mTHP 保持 opt-in（TRANSHPARENT_HUGEPAGE=madvise + 64kB=inherit），
  ART 堆因此保持 4K；不要再把 THP 改回 always。
- 已修（A）：memcomp 的 reservation 否决会让 split_folio() 返回 -EBUSY，UFFDIO_MOVE
  因此整段失败、重试时撞上已搬移的目的页得到 -EEXIST。现在 move 路径遇到
  `folio_memcomp_reserved()` 时有界等待（最多 100×~0.1ms）后重试 split，
  避免把短暂的 store 窗口暴露给用户态。
- 已修（C，2026-12-01）：`mm/userfaultfd.c` 的 `move_pages()` 主循环未在每轮开头重置 `err = 0`。
  64KB large folio 触发任意一次 `-EAGAIN` 后，下一轮 `move_pages_ptes()` 成功搬移该页（`ret > 0`），
  但 `err` 仍保留 `-EAGAIN`，导致 `continue` 跳过 `dst_addr/src_addr/moved` 推进；再下一轮对着已搬入的
  `dst_addr` 撞 `-EEXIST` 中断，剩余尾部页未搬移（直接复现 `moved=49152` → 重试 `EEXIST` → 尾部页空/userfault）。
  已在 `move_pages()` 循环开头补上 `err = 0;`。
- 遗留观察（B）：PTE-mapped large folio 的 split/migration 还原依赖 6.12 mm 代码与
  6.6 vendor 头/arch 的混合实现，可能把未参与搬移的 PTE 还原错（零页）。
  根治需要统一 mm 代际（6.12/6.18 基线），暂不做。

## 尚未完成

- 真机刷入/启动验证
- shmem/tmpfs
- writeback
- 异步压缩
- 真机性能 A/B

## 注意

这是实验分支，不要直接当作日常主线。

## shmem 尝试记录

0006 的 shmem 最小接入已尝试，但在 QEMU tmpfs 压力下出现：

    get_swap_device: Bad swap file entry
    Kernel panic

当前已回退 mm/shmem.c，保留已验证的匿名页路径。shmem 需要补齐 load/invalidate 路径后再启用。

## GitHub CI

memcomp 构建已通过：

    run 31 success
    AnyKernel3-none-none-6.6.143-memcomp-ci-20261119.zip

该次使用 ksu_type=none、afdo_mode=off 验证打包链路。
KSU + AutoFDO 完整配置仍需补测。

## CI 产物启动验证

CI artifact Image 已在 QEMU 验证（CPU max，Oryon 指令集）：

    before: 0 0 0
    under:  359686144 3160300 4657152
    after:  427139072 3750559 5406720

无 memcomp 崩溃；末尾 panic 仅为 init 主动退出。

## 完整配置 CI + QEMU 验证

GitHub Actions run 32 success：

    ksu_type=ksu
    susfs_enable=false
    afdo_mode=use
    memcomp_enable=true
    AnyKernel3-KSU-32734-6.6.143-memcomp-ksu-20261119.zip

CI Image 已在 QEMU（-cpu max）启动：

    before: 0 0 0
    under:  270876672 2383140 3682304
    after:  36864 2413 69632

无 memcomp 崩溃；末尾 panic 仅为 init 主动退出。

## 模式数据压力测试

1400MB 可压缩 pattern，min_free=500MB：

无 memcomp：

    touched 1400 MB in 1900.4 ms
    MemFree 544228 kB
    Inactive(anon) 0 kB

有 memcomp：

    touched 1400 MB in 1525.8 ms
    stat 242323456 16505098 17403904
    MemAvailable 16300 kB

单次结果，仅用于功能验证，不作为最终性能结论。

## shmem/tmpfs 接入

补齐了 shmem swapin 的 memcomp load/invalidate 路径。QEMU tmpfs 压力测试：

    before: 0 0 0
    pressure: 422699008 149349 2437120
    after: 138362880 422731 3616768

无 WARNING/Bad swap/OOM。

## shmem 数据一致性验证

QEMU tmpfs 写入 400MB pattern，memhog 1100MB 压力后读回校验：

    VERIFY_OK 400 MB
    pressure stat: 339181568 23607871 28016640

无 WARNING/Bad swap/OOM。

## CI 产物 shmem 数据完整性

CI 构建的 KSU+AFDO+memcomp+shmem Image 在 QEMU 验证：

    shmemtest wrote 400 MB
    VERIFY_OK 400 MB
    MemAvailable: 1672 kB

无 WARNING/Bad swap/OOM；末尾 panic 仅为 init 退出。

## 重复基准

pattern 1400MB，3 次：

memcomp: 1529.1 / 1530.6 / 1513.5 ms
baseline: 1468.1 / 2843.0 / 1460.3 ms

QEMU 噪声大，不能据此宣称速度提升。

## 大页测试

已加入恢复后 large folio 的 deferred split 处理（0010）。QEMU THP 压力下未崩溃，但 memcomp stat 仍为 0，说明大页回收路径尚未真正触发压缩。

## THP 复测

1000MB MADV_HUGEPAGE + 700MB 第二进程，min_free=200MB：

    memcomp stat 仍为 0 0 0
    AnonHugePages 约 1.65GB
    无 WARNING/Bad swap/OOM

large folio 的 memcomp 压缩路径仍未打通。

## 最新 CI

run 34 success：

    AnyKernel3-KSU-32734-6.6.143-memcomp-thp-20261119.zip

包含 shmem + large folio deferred split。

## large folio 上限说明

MEMCOMP_MAX_COMPRESS_PAGES=16，即单次最多 16 页（64KB）。
QEMU 测试使用 2MB PMD 大页（512 页），超出上限，stat=0 属于预期，不是崩溃。
0010 只处理 1..16 页恢复后的 deferred split。

## 回滚说明

- 日常主线 main 未被修改
- 所有实验改动在 memcomp-6.6
- 回滚只需切回 main / 恢复 boot 备份
- 实验内核关闭 ZRAM/ZSWAP，不能直接作为日常启动项

## UFFDIO_MOVE 修复

真机发现 ART MarkCompact 报：

    ioctl_userfaultfd: move failed: Bad address

补入 0001 每页 exclusivity 检查与 0004 memcomp entry move 支持。

## 真机 UFFDIO_MOVE 修复验证

新内核 uname 6.6.143-oneplus13-4k-aosp16-ge1b346b6b4f4。
静置 5 分钟：

    uptime 343s，无软重启
    logcat crash UFFDIO_MOVE 计数 0
    memcomp stat 779644928 314685152 322609152
    无 memcomp/UFFD panic

ART GC 崩溃不再出现。

## 真机更长时间观察

新 UFFD 内核静置约 14 分钟：

    uptime 854s
    UFFDIO_MOVE crash 0
    memcomp stat 1130950656 461510640 471355392
    无软重启

## 0009 large folio 批量 unmap

已补入 mm/memcomp_rmap.h 和 rmap 批量 unmap 路径；适配 6.6 set_tlb_ubc_flush_pending 签名。

## 0008 异步压缩

已补入 memcomp_async 路径（MEMCOMP_ASYNC_PAGES=32），QEMU 4K/THP 压力测试无 WARNING/BUG，stat 增长正常。

## SUSFS

后续构建默认关闭 SUSFS（workflow susfs_enable 默认 false）。

## 0012 精确 token residency

已补入 mincore 对 memcomp token 的精确查询（含 shmem），适配 6.6 swp_offset API；无 writeback 时 MC16_SWAPPED 直接视为不可读。

## 0014 selftest

memcomp selftest 已在 QEMU 通过：256 个 memcomp PTE，pageout/refault 数据完整性通过，refault 后全部 present。swap 相关用例因无 active swap 跳过。

## 0015/0016 文档

已补入 design.rst 和 admin-guide.rst 到 other_patch/memcomp/docs/。

## QEMU A/B

2 GiB QEMU：baseline 在 memhog 1900MB 时 OOM；memcomp 无 OOM，统计见 other_patch/memcomp/bench/qemu-ab-result.md。

## QEMU 8 轮 soak

8 轮 memhog 压力后 selftest 仍通过，无 WARNING/BUG/OOM，统计见 other_patch/memcomp/bench/qemu-soak-result.md。

## UFFDIO_MOVE 合成测试

1MB 源范围 MADV_PAGEOUT 后得到 256 个 memcomp PTE；UFFDIO_MOVE 返回 0，moved=1048576，目标数据 VERIFY_OK。

## CI run 37

最新分支 CI 构建成功（memcomp=true, SUSFS=false）。CI 镜像 QEMU 运行 selftest 与 UFFDIO_MOVE 测试均通过，详见 other_patch/memcomp/bench/ci-run-37.md。

CI 镜像额外通过 shmem 400MB 压力数据校验（VERIFY_OK 400 MB）。

## zstd vs lz4hc

QEMU 256MB PAGEOUT：zstd 约 17.2s，lz4hc 约 50.5s；压缩结果和池占用 zstd 略优，refault 差异在噪声内。详见 other_patch/memcomp/bench/compressor-comparison.md。

## 真机 large folio UFFD 现象

4K/NOHUGEPAGE 整段和逐页均通过；64KB THP 的最后一个 chunk 出现 EAGAIN 后 EEXIST，目标页读取阻塞。详见 uffd-large-folio-phone.md。

## UFFDIO_MOVE single-PTE 修复

6.6 vendor batched-PTE 路径在 large folio 最后一段会留下部分 destination PTE（EEXIST）。暂时改为每次只移动一个 PTE，优先保证正确性。

## 最优 UFFDIO_MOVE 修复

批量路径限制在 src/dst 两个 PMD 的共同边界内，保留普通批量搬移，避免 dst_pte 越过自身页表。

## UFFDIO_MOVE hybrid 修复

批量路径按 src/dst 双 PMD 边界；如果源 folio 曾经是 large folio（split THP），强制单 PTE 搬移，避免 batched present 路径错误。

## UFFDIO_MOVE adjacent-VMA 修复

相邻/合并 VMA 时整个 UFFDIO_MOVE 范围强制单 PTE；非相邻范围保留双 PMD 边界批量。此前的 large-folio force_single 试验逻辑已移除。

## UFFD 清理

移除了相邻 VMA force_single、双 PMD 启发式和临时 printk，保留原始 6.6 UFFD 实现与 memcomp 0004 分支，准备局部回移 upstream 6.12 move 实现。

## UFFDIO_MOVE 局部回移 upstream 6.12

移除 vendor batched move_present_ptes，改用 upstream 6.12 的单页 move_pages_pte + move_present_pte + anon_vma 序列化；保留 memcomp token 分支。QEMU pagewise THP 测试 ALL_OK。

## UFFD 回移已回滚

恢复为 0001/0004 的 UFFDIO_MOVE memcomp 支持，移除 upstream 6.12 回移、单页/相邻 VMA/双 PMD 等实验修复。

## UFFD 实验清理

移除 contpte unfold、相邻 VMA、单 PTE、双 PMD、upstream 回移和所有调试 printk，恢复 vendor UFFDIO_MOVE + memcomp 0001/0004。

## 精简统计 + KUnit

- 新增 user_events: evictions/evicted_pages/refaults/refault_pages
- async eviction 计数
- KUnit format 4/4 + zero 3/3
