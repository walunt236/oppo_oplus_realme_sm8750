# 架构说明

## 1. 定位

本仓库**不含内核源码**，只负责构建编排：内核在每次构建时从 `OnePlusOSS` 拉取，再与骁龙上游做三方合并。
GitHub Actions 只做任务下发、日志汇总与产物归档；实际编译发生在自托管 runner（`kbuild`，Hyper-V 上的 Ubuntu 虚拟机）。

```
GitHub（调度/日志/artifact）
   └── self-hosted runner: kbuild  ←── 真正的编译与打包都在这里
         ├── ~/.toolchains         Clang 19（Bouteillepleine/Clang）+ Android build-tools
         ├── ~/.thinlto-cache      ThinLTO 缓存（按工具链目录名隔离）
         ├── ~/.cache_patches      补丁仓、build_state、afdo、ak3tools
         ├── ~/share/out           产物与历史包
         └── kernel_workspace/     内核源码树（含 out/，增量构建复用）
```

## 2. 执行环境与持久化

| 路径 | 内容 | 跨运行保留 |
|---|---|---|
| `~/.toolchains/Clang-*` | 交叉编译器 | 是（`[秒过]` 的来源） |
| `~/.toolchains/build-tools-main` | bison/flex 等宿主工具 | 是 |
| `~/.cache_patches/` | susfs4ksu / zram_patches / SukiSU_patch / wild_patches 补丁仓、`build_state`、`afdo/` | 是 |
| `~/.ccache` | ccache 缓存（上限 20G） | 是 |
| `~/.thinlto-cache/<CLANG_DIR_NAME>` | ThinLTO 链接缓存（上限 4G，按工具链隔离） | 是 |
| `~/share/out` | AK3 安装包、`history/`（保留 5 个）、`rej/`、`qcom_conflicts/` | 是 |
| `kernel_workspace/` | 内核树 + `out/` + `AnyKernel3/` | 是 |
| `/tmp/*_state.env` | 子脚本回传变量 | **是**（self-hosted 不清 `/tmp`，各脚本开头需自行重置） |

工具链身份（版本、目录名、下载地址）与外部仓库地址统一在 `scripts/build.env` 定义，换编译器只改 `CLANG_RELEASE` 一行。

## 3. 流水线

| # | step | 脚本 | 关键动作 | 失败即中止 |
|---|---|---|---|---|
| 1 | 同步仓库代码 | 内联 | 从 GitHub 浅拉当前分支并 `reset --hard` | 是 |
| 2 | 代码静态检查 | `lint.sh` | `bash -n`、CRLF、heredoc、配置片段、YAML、内联 run 块 | 是 |
| 3 | 环境初始化 | `init_env.sh` | 磁盘预检 → 克隆内核源码 → 骁龙上游合并 → 工具链 | 是 |
| 4 | ccache 配置 | `ccache_setup.sh` | 设置 ccache 环境与上限 | 是 |
| 5 | 清除旧 ccache | 内联 | 仅 `ccache_update=true` | 否 |
| 6 | 应用补丁 | `apply_patches.sh` | 顺序调用 19 个功能模块（`finalize.sh` 置于末尾统一汇总 reject） | 视补丁严格度 |
| 7 | 注入配置 | `config_inject.sh` | 18 个配置片段 + `setup.c` 早期 cmdline + LOCALVERSION | 是 |
| 8 | 准备 AutoFDO | 内联 | 选 profile、校验自采样本符号表一致性 | 是 |
| 9 | 配置与编译内核 | `build_kernel.sh` | defconfig → 校验（诊断模式在此导出退出）→ `make Image` → IKCFG 与 AFDO 匹配率校验 | 是 |
| 10 | 上传诊断配置 | — | `diagnosis=true` 时导出 `.config` | 是 |
| 11 | 汇总日志 | 内联 | 打印 `build_summary.log` | 否（`always()`） |
| 12 | 打包发布 | `package.sh` | AnyKernel3 → zip → 存档 | 是 |
| 13 | 生成构建战报 | 内联 | 汇总配置矩阵与关键指标写入 `$GITHUB_STEP_SUMMARY` | 否（`always()`） |
| 14 | 上传安装包 | — | zip + 日志上传 artifact（7 天） | 否 |
| 15 | 上传 ccache 日志 | — | 仅 `ccache_debug=true` | 否 |

## 4. 状态传递

三条通道，各有边界：

- **`$GITHUB_ENV`**：跨 step 传递（`KERNEL_VERSION_FULL`、`BT_DIR_NAME`、`LOCALVER`、`PATCH_HASH`、`CFG_HASH` 等）
- **`$GITHUB_OUTPUT`**：step 输出（`ak3name` → artifact 上传）
- **`/tmp/*_state.env`**：子脚本 → 主脚本回传（子进程改不了父进程环境），目前有 `ksu_state.env`、`prefetch_state.env`

注意第 3 条：因为 runner 不清 `/tmp`，`kernelsu.sh` 每次开头会 `: > /tmp/ksu_state.env` 重置；新增 state 文件必须遵守同样约定，否则会读到上一次构建的值。

## 5. 增量构建

`build_kernel.sh` 用两段哈希判断能否增量：

| 指纹 | 组成 | 作用 |
|---|---|---|
| `PATCH_HASH` | OEM `HEAD` + `git status/diff` + 未跟踪补丁文件内容 + 工具链/AFDO/开关/`build.env`/`build_kernel.sh` 的 md5 | 源码与构建参数是否变化 |
| `CFG_HASH` | `out/.config` 的 md5 | 配置是否变化；变化则强制全量 |

命中时执行 `git ls-files | xargs touch -d @1500000000` 钳制 mtime，让 `make` 只重编被补丁改动的文件。
ccache 按内容寻址（`CCACHE_COMPILERCHECK=content`），跨构建复用。

## 6. 校验关卡

| 关卡 | 位置 | 拦什么 |
|---|---|---|
| 静态检查 | `lint.sh` + `.github/workflows/lint.yml` | 语法、CRLF、heredoc、配置冲突、YAML、工作流内联 run 块、shellcheck（push/PR 即跑，约 30 秒） |
| 磁盘预检 | `common.sh: need_disk` | 空间不足（全量 20G / 增量 3G） |
| `assert_config` | `build_kernel.sh` | 12 项关键配置未落进 `.config` |
| ABI 保护 | 同上 | `TASK_IO_ACCOUNTING`/`TASK_XACCT` 被关（会破坏 `task_struct` 布局） |
| IKCFG 内嵌校验 | 同上 | 产物里的配置与实际 `.config` 不一致（配置陈旧） |
| zram 标记 | 同上 | 调优代码没编进去（增量复用了旧 `.o`） |
| AutoFDO 匹配率 | 同上 | profile 与 vmlinux 符号表对不上 |
| `.rej` 汇总 | `finalize.sh` | 补丁静默失败 |

## 7. 补丁体系

两类来源：

- **仓库内**（`other_patch/`）：自维护补丁与 overlay，随仓库版本化
- **运行时拉取**：`susfs4ksu`（官方源在 GitLab）、`mrcxlinux/kernel_patches`、`ShirkNeko/SukiSU_patch`、`WildKernels/kernel_patches`，缓存进 `~/.cache_patches`

应用策略分 `strict`（失败即 `die`）与 `nonstrict`（打 `.rej` 后继续），由 `apply_patch_file` 的 `mode` 决定。
SUSFS 在 `KSU_CHANNEL=release` 时会回退到 KernelSU 发布同期的提交，避免大面积 reject。

骁龙上游合并是「冲突文件取上游版本 + 调度子系统整体对齐上游」的策略：本地定制依赖后续补丁重新打上去，若某补丁在新基线上失配，会退化成上游行为（靠 `.rej` 汇总兜底）。

## 8. 常见故障

| 现象 | 原因 | 处理 |
|---|---|---|
| 派发后一直「等待中」 | `kbuild` runner 离线 | 启动 Hyper-V 虚拟机与 runner 服务 |
| `磁盘预检` 报错 | 剩余空间不足 | 清 `kernel_workspace/common/out` 或 `ccache -C` |
| 某个补丁 `FAILED` | 上游基线变了 | 看 `$OUT_DIR/rej/`，重新生成补丁 |
| `配置未生效: CONFIG_xxx` | defconfig 里被 select 或片段被覆盖 | 检查 `configs/features/` 与 `check_configs.py` 输出 |
| AutoFDO 匹配率 <50% | profile 与 vmlinux 不是同一次构建 | 用 `afdo_mode=generate` 的内核重新采样 |
| 构建很慢 | `PATCH_HASH` 变化触发全量 | 正常；若仅改注释仍全量，检查 `git status` 是否被无关文件污染 |

## 9. 新增一个功能模块

1. 复制 `scripts/features/_template.sh` 为 `scripts/features/<name>.sh`，实现开关判断与幂等逻辑
2. 配置项放 `configs/features/<name>.config`（不要直接往 `config_inject.sh` 里塞 `echo`）
3. 在 `apply_patches.sh` 里按顺序加一行调用
4. 新补丁放 `other_patch/<name>/`，用 `apply_patch_file` 的 `strict`/`nonstrict`
5. 需要对外暴露就用 `workflow_dispatch` 加输入，并在 `kernel.yml` 的 `env` 里映射
6. 更新 `scripts/features/README.md` 状态表，跑 `bash scripts/lint.sh`

## 10. 设计约束（有意不做）

- **不加 `ubuntu-latest` 构建兜底**：脚本依赖 `~/.toolchains` 缓存与 sudo apt 环境，托管 runner 上大概率超时
- **不拆 `build_kernel.sh`**：它是构建关键路径，拆分收益是"好看"，风险是"炸构建"
- **不引入 PR 流程**：单人维护，`push` 级 lint 已足够
