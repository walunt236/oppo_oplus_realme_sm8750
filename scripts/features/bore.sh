#!/usr/bin/env bash
# BORE 调度器：Hipuu 适配版（KABI 保留槽 1 存指针 + kzalloc bore_ctx）
set -euo pipefail

WS="${GITHUB_WORKSPACE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
export GITHUB_WORKSPACE="$WS"
source "$WS/scripts/common.sh"

if [[ "${BORE_ENABLE:-true}" != "true" ]]; then
  info "[BORE] 未启用，跳过"
  exit 0
fi

COMMON="$WS/kernel_workspace/common"
PATCH_DIR="$WS/other_patch/bore"
[[ -f "$PATCH_DIR/bore-7.0.0.patch" ]] || die "[BORE] 缺少补丁: $PATCH_DIR/bore-7.0.0.patch"
cd "$COMMON" || die "[BORE] 无法进入内核目录: $COMMON"

info "[BORE] 应用 7.0.0 补丁 + 7.0.1r2 审计修复..."
if ! patch -p1 -N -t -F 3 < "$PATCH_DIR/bore-7.0.0.patch" > /tmp/bore.log 2>&1; then
  if grep -q "FAILED" /tmp/bore.log; then
    grep -E 'FAILED|Hunk' /tmp/bore.log | head -10 || true
    die "[BORE] 关键补丁存在失败 hunk，中止构建以防 KABI/空指针 panic"
  fi
fi
grep -q 'ANDROID_KABI_USE(1, struct bore_ctx \*bore)' include/linux/sched.h \
  || die "[BORE] include/linux/sched.h 未命中 KABI 槽位 1，中止构建"
grep -q 'sched_init_bore();' kernel/sched/core.c \
  || die "[BORE] kernel/sched/core.c 缺少 sched_init_bore() 调用，中止构建"
# 完全体：sched_bore=1，开机即接管（用户确认此默认可开机）
if [ -f kernel/sched/bore.c ] && grep -q "sched_bore.*= 0;" kernel/sched/bore.c; then
  sed -i "s/^\(u8 \+__read_mostly \+sched_bore \+=\) 0;/\1 1;/" kernel/sched/bore.c
  info "[BORE] sched_bore 默认值改为 1（完全体）"
fi

# 修复：补丁漏加 include 的文件（core.c；注：6.6 中 debug.c 由 build_utility.c 内嵌编译，自身无 #include）
python3 - << 'PYEOF' | tee -a "$LOG_FILE"
files = ["kernel/sched/core.c"]
syms = ("effective_prio_bore", "bore_score", "sched_init_bore")
anchors = ['#include "sched.h"', '#include "sched/debug.h"', '#include <linux/sched.h>']
for p in files:
    try:
        s = open(p, encoding="utf-8").read()
    except FileNotFoundError:
        continue
    if "linux/sched/bore.h" in s:
        continue
    if not any(k in s for k in syms):
        continue
    for a in anchors:
        if a in s:
            s = s.replace(a, "#include <linux/sched/bore.h>\n" + a, 1)
            open(p, "w", encoding="utf-8").write(s)
            print("[INFO] [BORE] %s 已补 include" % p)
            break
    else:
        print("[WARN] [BORE] %s 未找到 include 锚点" % p)
PYEOF
# BORE 7.0.1r2 审计修复（XiaoZuo1120 issue #84 / PR #83）
# 1) 子进程计数改用 RCU 链表迭代，避免直接读 head->next 的竞态
# 2) fork 时清除继承的 sleep credit
# 3) 唤醒 credit 先换算成虚拟时间，再从 deadline 扣除
# 4) reciprocal LUT[0] 显式置 0，避免未初始化索引
python3 - << 'PYEOF' | tee -a "$LOG_FILE"
import re

def patch_file(path, fn):
    try:
        s = open(path, encoding="utf-8").read()
    except FileNotFoundError:
        print("[WARN] [BORE] 缺少 %s，跳过 7.0.1 修复" % path)
        return
    s2 = fn(s)
    if s2 != s:
        open(path, "w", encoding="utf-8").write(s2)
        print("[INFO] [BORE] 7.0.1 修复已应用到 %s" % path)
    else:
        print("[WARN] [BORE] %s 未匹配到 7.0.1 修复点" % path)

new_count = '''static inline u32 count_children_upto2(struct task_struct *p)
{
	struct task_struct *child;
	u32 count = 0;

	list_for_each_entry_rcu(child, &p->children, sibling) {
		if (++count >= 2)
			break;
	}
	return count;
}'''

def fix_bore_c(s):
    s = re.sub(r'static inline u32 count_children_upto2\(struct task_struct \*p\) \{.*?\n\}',
               new_count, s, count=1, flags=re.S)
    if "ctx->credit_sleep  = 0;" not in s:
        s = s.replace("\tctx->burst_time    = 0;\n\tctx->stop_update   = false;",
                      "\tctx->burst_time    = 0;\n\tctx->credit_sleep  = 0;\n\tctx->stop_update   = false;", 1)
    if "bore_reciprocal_lut[0] = 0;" not in s:
        s = s.replace("\tfor (int i = 1; i <= BURST_CACHE_SAMPLE_LIMIT; i++)",
                      "\tbore_reciprocal_lut[0] = 0;\n\tfor (int i = 1; i <= BURST_CACHE_SAMPLE_LIMIT; i++)", 1)
    # 跨核迁移且 (s64)slept <= 0 时也必须清零 credit_sleep，避免下次唤醒复用陈旧时间戳
    s = s.replace(
        "\tslept = rq_clock(task_rq(p)) - p->se.bore->credit_sleep;\n"
        "\t\tif ((s64)slept > 0) {\n"
        "\t\t\tp->se.bore->credit_sleep = 0;\n"
        "\t\t\tcredit = slept < cap ? slept : cap;",
        "\tslept = rq_clock(task_rq(p)) - p->se.bore->credit_sleep;\n"
        "\t\tp->se.bore->credit_sleep = 0;\n"
        "\t\tif ((s64)slept > 0) {\n"
        "\t\t\tcredit = slept < cap ? slept : cap;",
        1,
    )
    # 动态切换 sched_bore 时遍历所有线程，避免非主线程残留旧权重
    s = s.replace(
        "static void readjust_all_task_weights(void) {\n"
        "\tstruct task_struct *task;\n"
        "\tstruct rq *rq;\n"
        "\tstruct rq_flags rf;\n\n"
        "\tscoped_guard(write_lock_irq, &tasklist_lock)\n"
        "\tfor_each_process(task) {",
        "static void readjust_all_task_weights(void) {\n"
        "\tstruct task_struct *g, *task;\n"
        "\tstruct rq *rq;\n"
        "\tstruct rq_flags rf;\n\n"
        "\tscoped_guard(write_lock_irq, &tasklist_lock)\n"
        "\tfor_each_process_thread(g, task) {",
        1,
    )
    return s

def fix_fair_c(s):
    old = "if (credit && se->deadline > credit)\n\t\t\tse->deadline -= credit;"
    new = ("if (credit) {\n"
           "\t\t\tu64 vcredit = calc_delta_fair(credit, se);\n\n"
           "\t\t\tif (se->deadline > vcredit)\n"
           "\t\t\t\tse->deadline -= vcredit;\n"
           "\t\t}")
    return s.replace(old, new, 1)

def fix_version(s):
    return s.replace('#define SCHED_BORE_VERSION  "7.0.0"',
                     '#define SCHED_BORE_VERSION  "7.0.1"', 1)

patch_file("kernel/sched/bore.c", fix_bore_c)
patch_file("kernel/sched/fair.c", fix_fair_c)
patch_file("include/linux/sched/bore.h", fix_version)
PYEOF
info "[BORE] 完成"
