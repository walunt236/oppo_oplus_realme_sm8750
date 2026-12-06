#!/usr/bin/env python3
"""simpleperf perf.data -> LLVM sample profile（函数级 + 相对行号 + DWARF 嵌套内联树）

为什么不用 llvm-profgen：
    llvm-profgen 的 checkPerfScriptType() 只接受带 LBR 分支记录的样本，
    而 arm64 设备普遍没有 LBR（simpleperf -b 报 branch stack not supported），
    ETM 又需要 bootloader 开启。本脚本绕过该限制：直接解析 perf.data 的
    调用栈叶子 IP，用 vmlinux 符号表 + llvm-symbolizer --inlines JSON 还原
    DWARF 内联栈，聚合出带嵌套内联调用点的规范 AutoFDO profile。

用法:
    perf2afdo.py <perf.data> [vmlinux] [输出文件]

输出格式（LLVM sample profile 文本）:
    func:总样本:入口样本
     行偏移[.discriminator]: 样本数
     行偏移[.discriminator]: 内联函数:子样本数
       子函数嵌套条目...
"""
import bisect
import collections
import glob
import json
import os
import re
import struct
import subprocess
import sys

CTX_MASK = 0xFFFFFFFFFFFFFF00      # perf 调用栈上下文标记的上界
KERN_SPAN = 0x40000000             # 内核文本地址窗口
MAX_LINE_OFF = 65535               # LLVM sample profile 行偏移上限

# <linux/perf_event.h> perf_event_sample_format 位定义
PERF_SAMPLE_IP = 1 << 0            # 0x1
PERF_SAMPLE_TID = 1 << 1           # 0x2
PERF_SAMPLE_TIME = 1 << 2          # 0x4
PERF_SAMPLE_ADDR = 1 << 3          # 0x8
PERF_SAMPLE_READ = 1 << 4          # 0x10 (变长)
PERF_SAMPLE_CALLCHAIN = 1 << 5     # 0x20
PERF_SAMPLE_ID = 1 << 6            # 0x40
PERF_SAMPLE_CPU = 1 << 7           # 0x80
PERF_SAMPLE_PERIOD = 1 << 8        # 0x100
PERF_SAMPLE_STREAM_ID = 1 << 9     # 0x200
PERF_SAMPLE_IDENTIFIER = 1 << 16   # 0x10000

LLVM_SUFFIX_RE = re.compile(r"\.llvm\.\d+$")
BAD_NAME_RE = re.compile(r"[\s:]")


def normalize_name(name):
    """去掉 ThinLTO 随机后缀；过滤空名 / '??' / 含空白或冒号的非法内联函数名。"""
    if not name:
        return None
    name = LLVM_SUFFIX_RE.sub("", name)
    if not name or name == "??" or BAD_NAME_RE.search(name):
        return None
    return name


def find_toolchain():
    cand = []
    clang_dir = os.environ.get("CLANG_DIR_NAME")
    if clang_dir:
        cand.append(os.path.expanduser("~/.toolchains/" + clang_dir + "/bin"))
    cand.append("/opt/toolchains/bin")
    cand += sorted(glob.glob(os.path.expanduser("~/.toolchains/Clang-*/bin")), reverse=True)
    for d in cand:
        if os.path.isfile(os.path.join(d, "llvm-nm")) and os.path.isfile(os.path.join(d, "llvm-symbolizer")):
            return d
    sys.exit("[ERROR] 找不到 llvm-nm / llvm-symbolizer")


def load_symbols(nm, vmlinux):
    out = subprocess.check_output([nm, "--defined-only", "-S", vmlinux], text=True, errors="replace")
    syms = []
    for line in out.splitlines():
        p = line.split()
        if len(p) >= 4 and p[2] in ("t", "T", "w", "W"):
            try:
                syms.append((int(p[0], 16), int(p[1], 16), p[3]))
            except ValueError:
                pass
    syms.sort()
    return syms, [s[0] for s in syms]


class Node:
    __slots__ = ("total", "body", "callsites")

    def __init__(self):
        self.total = 0
        self.body = collections.Counter()
        self.callsites = {}


def symbolize_inlines(symb, vmlinux, sorted_addrs):
    """--inlines --output-style=JSON：单行 JSON 与输入地址严格 1:1 对齐。

    返回 {addr: [(name, line_off, disc), ...]}，帧序为 [最内层 .. 最外层]。
    """
    if not sorted_addrs:
        return {}
    inp = "\n".join("0x%x" % a for a in sorted_addrs) + "\n"
    res = subprocess.run(
        [symb, "--inlines", "--output-style=JSON", "--obj=" + vmlinux],
        input=inp,
        text=True,
        capture_output=True,
        check=True,
    )
    loc = {}
    out_lines = [ln for ln in res.stdout.splitlines() if ln.strip()]
    if len(out_lines) != len(sorted_addrs):
        print(
            "[WARN] llvm-symbolizer 返回行数(%d)与地址数(%d)不一致，按最小长度对齐"
            % (len(out_lines), len(sorted_addrs)),
            file=sys.stderr,
        )
    for addr, raw in zip(sorted_addrs, out_lines):
        try:
            obj = json.loads(raw)
        except json.JSONDecodeError:
            continue
        frames = []
        for fr in obj.get("Symbol") or []:
            name = normalize_name(fr.get("FunctionName"))
            line = int(fr.get("Line") or 0)
            start = int(fr.get("StartLine") or 0)
            disc = int(fr.get("Discriminator") or 0)
            off = None
            if line > 0 and start > 0 and line >= start and 0 <= line - start < MAX_LINE_OFF:
                off = line - start
            frames.append((name, off, disc))
        if frames:
            loc[addr] = frames
    return loc


def add_sample(root, addr, cnt, frames, find_sym):
    """把一条样本累加进嵌套内联树；返回 True 表示已计入（含安全退化）。"""
    top = normalize_name(find_sym(addr) or "")
    if not top:
        return False
    seq = list(reversed(frames))  # 外->内
    node = root.setdefault(top, Node())
    node.total += cnt
    for i, (_name, off, disc) in enumerate(seq):
        if off is None:
            # 当前帧行号不可用于 profile：total 已计，安全结束（不产出残缺节点）
            return True
        if i == len(seq) - 1:
            node.body[(off, disc)] += cnt
            return True
        next_name, next_off, _next_disc = seq[i + 1]
        if next_name is None or next_off is None:
            # 下一帧无效：退化为当前层 body
            node.body[(off, disc)] += cnt
            return True
        child = node.callsites.setdefault((off, disc), {}).setdefault(next_name, Node())
        child.total += cnt
        node = child
    return True


def _key(off, disc):
    return ("%d.%d" % (off, disc)) if disc > 0 else ("%d" % off)


def write_node(f, node, depth, stats):
    indent = " " * depth
    for (off, disc), c in sorted(node.body.items()):
        f.write("%s%s: %d\n" % (indent, _key(off, disc), c))
        stats["body_lines"] += 1
    for (off, disc), callees in sorted(node.callsites.items()):
        for callee, child in sorted(callees.items()):
            f.write("%s%s: %s:%d\n" % (indent, _key(off, disc), callee, child.total))
            stats["nested_callsites"] += 1
            write_node(f, child, depth + 1, stats)


def main():
    if len(sys.argv) < 2:
        sys.exit("用法: perf2afdo.py <perf.data> [vmlinux] [输出文件]")
    perf = sys.argv[1]
    vmlinux = sys.argv[2] if len(sys.argv) > 2 else os.path.expanduser("~/.cache_patches/afdo/vmlinux.latest")
    out_path = sys.argv[3] if len(sys.argv) > 3 else os.path.expanduser("~/.cache_patches/afdo/kernel.afdo")
    tc = find_toolchain()
    nm, symb = os.path.join(tc, "llvm-nm"), os.path.join(tc, "llvm-symbolizer")

    with open(perf, "rb") as fp:
        data = fp.read()
    if len(data) < 56 or data[:8] != b"PERFILE2":
        sys.exit("[ERROR] 非法 perf.data（缺少 PERFILE2 魔数）")

    _magic, _hsize, _attr_size, attrs_off, _attrs_sz, data_off, data_sz = struct.unpack_from("<7Q", data, 0)
    _a_type, _a_size = struct.unpack_from("<II", data, attrs_off)
    _config, period, sample_type, _rf = struct.unpack_from("<4Q", data, attrs_off + 8)
    print("[INFO] 采样率=%d sample_type=0x%x" % (period, sample_type))
    if sample_type & PERF_SAMPLE_READ:
        sys.exit("[ERROR] 暂不支持带 PERF_SAMPLE_READ 变长字段的 perf.data")

    syms, addrs = load_symbols(nm, vmlinux)
    stext_link = next((a for a, s, n in syms if n == "_stext"), 0)
    if not stext_link:
        sys.exit("[ERROR] vmlinux 中找不到 _stext")

    def find_sym(addr):
        i = bisect.bisect_right(addrs, addr) - 1
        if i < 0:
            return None
        a, s, n = syms[i]
        if s > 0:
            return n if addr < a + s else None
        return n if addr < a + 0x100000 else None

    def u64(p):
        return struct.unpack_from("<Q", data, p)[0]

    data_end = min(len(data), data_off + data_sz) if data_sz > 0 else len(data)
    off, runtime_base = data_off, None
    leaf_ips = collections.Counter()
    n_all = n_kern = 0
    while off + 8 <= data_end:
        t, _misc, sz = struct.unpack_from("<IHH", data, off)
        if sz < 8 or off + sz > data_end:
            break
        if t == 1:  # PERF_RECORD_MMAP
            if sz > 40:
                addr = struct.unpack_from("<Q", data, off + 16)[0]
                name = data[off + 40:off + sz].split(b"\x00")[0].decode("utf-8", "replace")
                if "kernel.kallsyms" in name and runtime_base is None:
                    runtime_base = addr
        elif t == 10:  # PERF_RECORD_MMAP2
            if sz > 72:
                addr = struct.unpack_from("<Q", data, off + 16)[0]
                name = data[off + 72:off + sz].split(b"\x00")[0].decode("utf-8", "replace")
                if "kernel.kallsyms" in name and runtime_base is None:
                    runtime_base = addr
        elif t == 9:  # PERF_RECORD_SAMPLE
            p = off + 8
            end = off + sz
            sample_ip = 0
            if sample_type & PERF_SAMPLE_IDENTIFIER:
                p += 8
            if sample_type & PERF_SAMPLE_IP and p + 8 <= end:
                sample_ip = u64(p)
                p += 8
            if sample_type & PERF_SAMPLE_TID:
                p += 8
            if sample_type & PERF_SAMPLE_TIME:
                p += 8
            if sample_type & PERF_SAMPLE_ADDR:
                p += 8
            if sample_type & PERF_SAMPLE_ID:
                p += 8
            if sample_type & PERF_SAMPLE_STREAM_ID:
                p += 8
            if sample_type & PERF_SAMPLE_CPU:
                p += 8
            if sample_type & PERF_SAMPLE_PERIOD:
                p += 8
            n_all += 1
            if (sample_type & PERF_SAMPLE_CALLCHAIN) and p + 8 <= end:
                nr = u64(p)
                p += 8
                leaf = None
                for _ in range(nr):
                    if p + 8 > end:
                        break
                    v = u64(p)
                    p += 8
                    if v >= CTX_MASK:
                        continue
                    leaf = v
                    break
                if leaf and runtime_base and runtime_base <= leaf < runtime_base + KERN_SPAN:
                    n_kern += 1
                    leaf_ips[leaf - runtime_base + stext_link] += 1
            elif sample_ip and runtime_base and runtime_base <= sample_ip < runtime_base + KERN_SPAN:
                n_kern += 1
                leaf_ips[sample_ip - runtime_base + stext_link] += 1
        off += sz

    if not runtime_base:
        sys.exit("[ERROR] perf.data 里没有内核 mmap 记录，无法确定 KASLR 基址")
    print("[INFO] 总样本=%d 内核叶子=%d 唯一地址=%d 运行时基址=0x%x"
          % (n_all, n_kern, len(leaf_ips), runtime_base))

    sorted_addrs = sorted(leaf_ips)
    inlines = symbolize_inlines(symb, vmlinux, sorted_addrs)

    root = {}
    unmapped = 0
    for a in sorted_addrs:
        top_sym = find_sym(a)
        if not top_sym:
            unmapped += 1
            continue
        cnt = leaf_ips[a]
        frames = inlines.get(a)
        if not frames:
            top = normalize_name(top_sym)
            if not top:
                unmapped += 1
                continue
            add_sample(root, a, cnt, [(top, 0, 0)], find_sym)
            continue
        add_sample(root, a, cnt, frames, find_sym)

    stats = {"body_lines": 0, "nested_callsites": 0}
    os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)
    with open(out_path, "w", encoding="utf-8", newline="\n") as f:
        for fn, node in sorted(root.items(), key=lambda kv: -kv[1].total):
            head = node.body.get((0, 0), 0)
            f.write("%s:%d:%d\n" % (fn, node.total, head))
            write_node(f, node, 1, stats)

    nailed = sum(n.total for n in root.values())
    print("[INFO] 已写出 %s" % out_path)
    print("[INFO] 函数=%d 行条目=%d 嵌套内联调用点=%d 未映射地址=%d 内核样本覆盖率=%.1f%%"
          % (len(root), stats["body_lines"], stats["nested_callsites"], unmapped,
             100.0 * nailed / max(n_kern, 1)))
    hot = sorted(root.items(), key=lambda kv: -kv[1].total)[:5]
    print("[INFO] 热点 Top5: " + ", ".join("%s(%d)" % (n[:24], nd.total) for n, nd in hot))

    profdata = os.path.join(tc, "llvm-profdata")
    if os.path.isfile(profdata) and os.access(profdata, os.X_OK):
        r = subprocess.run([profdata, "show", "--sample", "--topn=10", out_path],
                           capture_output=True, text=True)
        if r.returncode != 0:
            sys.stderr.write(r.stdout + r.stderr)
            sys.exit("[ERROR] llvm-profdata show 校验失败（exit %d）" % r.returncode)
        print("[INFO] llvm-profdata show --sample 校验通过（LLVM 原生解析）")
    else:
        print("[WARN] 未找到 llvm-profdata，跳过语法校验")

    return 0


if __name__ == "__main__":
    sys.exit(main())
