# WildKernels 小补丁（本地固化）

来源仓库：<https://github.com/WildKernels/kernel_patches>
分支：`main`
固化时的上游 commit：`70c394f16d82b0f85a4f07617630d82dde6d203c`

经全仓逐行代码审计，已剔除 10 个存在数学/溢出 bug、ARM64 死代码、已被 Linux 6.3+ 主线合入或带来明显副作用的补丁（`int_sqrt`、`optimized_mem_operations`、`file_struct_8bytes_align`、`mem_opt_prefetch`、`increase_ext4_default_commit_age`、`increase_sk_mem_packets`、`minimise_wakeup_time`、`reduce_freeze_timeout`、`silence_system_logspam`、`adjust_cpu_scan_order`），仅保留以下 3 个经审计无副作用的补丁：

| 补丁 | 使用方 | 作用 |
|---|---|---|
| `reduce_cache_pressure.patch` | `hmbird` | `vfs_cache_pressure` 默认值 `100 -> 50` |
| `silence_irq_cpu_logspam.patch` | `hmbird` | 降低 IRQ 迁移刷屏日志级别 |
| `clear_page_16bytes_align.patch` | `wild_extra` | `clear_page` 16 字节对齐 |
