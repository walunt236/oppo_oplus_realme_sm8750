# WildKernels 小补丁（本地固化）

来源仓库：<https://github.com/WildKernels/kernel_patches>
分支：`main`
固化时的上游 commit：`70c394f16d82b0f85a4f07617630d82dde6d203c`

取出的目录：上游 `common/`（13 个补丁）。统一转为 LF 行尾，内容未做任何修改。
用途：原先由 `scripts/features/hmbird.sh`（11 个）与 `scripts/features/wild_extra.sh`（2 个）
从构建机缓存 `$HOME/.cache_patches/wild_patches/common/` 读取；上游一旦删改分支或删除文件，
构建就会静默退化。固化到仓库后，构建不再依赖上游仓库状态，也不会出现“补丁悄悄不再应用”。

| 补丁 | 使用方 | 作用 |
|---|---|---|
| optimized_mem_operations.patch | hmbird | lib/string.c 常用字符串/内存操作优化 |
| file_struct_8bytes_align.patch | hmbird | struct file 字段布局对齐 |
| reduce_cache_pressure.patch | hmbird | vfs_cache_pressure 默认 100→50 |
| mem_opt_prefetch.patch | hmbird | arm64 copy_template 预取提示 |
| increase_ext4_default_commit_age.patch | hmbird | ext4 commit age 放宽 |
| int_sqrt.patch | hmbird | int_sqrt 3 倍速实现 |
| increase_sk_mem_packets.patch | hmbird | 加大 socket 默认缓冲包数 |
| minimise_wakeup_time.patch | hmbird | alarmtimer 唤醒时间最小化 |
| reduce_freeze_timeout.patch | hmbird | 冻结超时缩短 |
| silence_irq_cpu_logspam.patch | hmbird | 屏蔽 IRQ/CPU 热插拔日志刷屏 |
| silence_system_logspam.patch | hmbird | 屏蔽系统通用日志刷屏 |
| adjust_cpu_scan_order.patch | wild_extra | CPU 扫描顺序调整 |
| clear_page_16bytes_align.patch | wild_extra | clear_page 16 字节对齐 |

维护：升级这些补丁时直接从上游下载新版本覆盖，并同步更新上面的 commit SHA。
