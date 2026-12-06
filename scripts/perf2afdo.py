#!/usr/bin/env python3
"""simpleperf perf.data -> LLVM sample profile（函数级 + 相对行号偏移级计数）

为什么不用 llvm-profgen：
    llvm-profgen 的 checkPerfScriptType() 只接受带 LBR 分支记录的样本，
    而 arm64 设备普遍没有 LBR（simpleperf `-b` 报 branch stack not supported），
    ETM 又需要 bootloader 开启。本脚本绕过该限制：直接解析 perf.data 的
    调用栈叶子 IP，用 vmlinux 符号表 + llvm-symbolizer JSON（--no-inlines）
    计算函数相对行偏移（Line - StartLine）与 discriminator，聚合出规范的 AutoFDO profile。

用法:
    perf2afdo.py <perf.data> [vmlinux] [输出文件]

输出格式（LLVM sample profile 文本）:
    func:总样本:入口样本
     行偏移[.discriminator]: 样本数
"""
import bisect
import collections
import glob
import json
import os
import struct
import subprocess
import sys

CTX_MASK = 0xFFFFFFFFFFFFFF00      # perf 调用栈上下文标记的上界
KERN_SPAN = 0x40000000             # 内核文本地址窗口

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


def find_toolchain():
    cand = []
    clang_dir = os.environ.get("CLANG_DIR_NAME")
    if clang_dir:
        cand.append(os.path.expanduser(f"~/.toolchains/{clang_dir}/bin"))
    cand.append("/opt/toolchains/bin")
    # 未指定 CLANG_DIR_NAME 时，按字典序倒序兜底（最新版本优先）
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


def symbolize_addrs(symb, vmlinux, sorted_addrs):
    """使用 --no-inlines --output-style=JSON 保证输入地址与结果严格 1:1 对齐。"""
    if not sorted_addrs:
        return {}
    inp = "\n".join("0x%x" % a for a in sorted_addrs) + "\n"
    res = subprocess.run(
        [symb, "--no-inlines", "--output-style=JSON", "--obj=" + vmlinux],
        input=inp,
        text=True,
        capture_output=True,
        check=True,
    )
    loc = {}
    out_lines = [l for l in res.stdout.splitlines() if l.strip()]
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
        sym_list = obj.get("Symbol") or []
        if not sym_list:
            continue
        frame = sym_list[0]
        line = int(frame.get("Line") or 0)
        start_line = int(frame.get("StartLine") or 0)
        disc = int(frame.get("Discriminator") or 0)
        if line > 0 and start_line > 0 and line >= start_line:
            loc[addr] = (line - start_line, disc)
    return loc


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
                # 纯 IP 采样（无 --call-graph）：直接用样本 IP 作为叶子
                n_kern += 1
                leaf_ips[sample_ip - runtime_base + stext_link] += 1
        off += sz

    if not runtime_base:
        sys.exit("[ERROR] perf.data 里没有内核 mmap 记录，无法确定 KASLR 基址")
    print("[INFO] 总样本=%d 内核叶子=%d 唯一地址=%d 运行时基址=0x%x"
          % (n_all, n_kern, len(leaf_ips), runtime_base))

    sorted_addrs = sorted(leaf_ips)
    loc = symbolize_addrs(symb, vmlinux, sorted_addrs)

    func_tot = collections.Counter()
    func_lines = collections.defaultdict(collections.Counter)
    unmapped = 0
    for a in sorted_addrs:
        fn = find_sym(a)
        if not fn:
            unmapped += 1
            continue
        cnt = leaf_ips[a]
        func_tot[fn] += cnt
        if a in loc:
            func_lines[fn][loc[a]] += cnt

    os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)
    with open(out_path, "w", encoding="utf-8", newline="\n") as f:
        for fn, tot in func_tot.most_common():
            head = func_lines[fn].get((0, 0), 0)
            f.write("%s:%d:%d\n" % (fn, tot, head))
            for (line_off, disc), c in sorted(func_lines[fn].items()):
                if disc > 0:
                    f.write(" %d.%d: %d\n" % (line_off, disc, c))
                else:
                    f.write(" %d: %d\n" % (line_off, c))

    nailed = sum(func_tot.values())
    print("[INFO] 已写出 %s" % out_path)
    print("[INFO] 函数=%d 行条目=%d 未映射地址=%d 内核样本覆盖率=%.1f%%"
          % (len(func_tot), sum(len(v) for v in func_lines.values()), unmapped,
             100.0 * nailed / max(n_kern, 1)))
    print("[INFO] 热点 Top5: " + ", ".join("%s(%d)" % (n[:24], c) for n, c in func_tot.most_common(5)))


if __name__ == "__main__":
    main()
