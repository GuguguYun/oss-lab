#!/usr/bin/env python3
"""Summarise the index_calculate_size() measurements.

usage: calc-report.py <workdir> <case>... ; prints markdown
workdir: native-<case>-<variant>-<round>.err (calcbench lines, depmod stderr),
         native-<case>-<variant>-<round>.rc, cg-<case>-<variant>/callgrind.out.*
"""
import glob
import re
import statistics as st
import sys

work = sys.argv[1]
cases = sys.argv[2:]
VARIANTS = [("master", "master (no check)"), ("A", "PR as posted: 64-bit total, check at the end"),
            ("B", "early return")]
NAMES = ["modules.dep.bin", "modules.alias.bin", "modules.symbols.bin", "modules.builtin.bin",
         "modules.builtin.alias.bin"]


def calls(f):
    res = []
    for line in open(f, errors="replace"):
        m = re.match(r"calcbench ns=(-?\d+) ins=(-?\d+) cyc=(-?\d+)", line)
        if m:
            res.append(tuple(int(x) for x in m.groups()))
    return res


def cg(case, v):
    dumps = []
    for f in glob.glob(f"{work}/cg-{case}-{v}/callgrind.out.*"):
        m = re.search(r"\.(\d+)\.(\d+)$", f)
        if not m:
            continue
        ir = None
        for line in open(f):
            mm = re.match(r"(summary|totals):\s+(\d+)", line)
            if mm:
                ir = int(mm.group(2))
        dumps.append((int(m.group(2)), ir))
    return [ir for _, ir in sorted(dumps)]


def fmt_range(xs):
    xs = sorted(xs)
    if not xs:
        return "-"
    return f"{st.median(xs) / 1000:.1f} ({xs[0] / 1000:.1f}-{xs[-1] / 1000:.1f})"


for case in cases:
    print(f"\n#### {case}\n")
    print("| variant | index | calls | Ir (callgrind) | µs, median (min-max) | instructions (perf) | cycles (perf) | depmod exit |")
    print("|---|---|---|---|---|---|---|---|")
    for v, desc in VARIANTS:
        runs = sorted(glob.glob(f"{work}/native-{case}-{v}-*.err"))
        per_run = [calls(f) for f in runs]
        rcs = sorted({open(f[:-4] + ".rc").read().strip() for f in runs})
        irs = cg(case, v)
        n = max([len(r) for r in per_run] + [len(irs)] + [0])
        for i in range(n):
            ns = [r[i][0] for r in per_run if len(r) > i]
            ins = sorted({r[i][1] for r in per_run if len(r) > i})
            cyc = [r[i][2] for r in per_run if len(r) > i]
            ins_s = "n/a" if ins == [-1] else ",".join(str(x) for x in ins[:3])
            cyc_s = "n/a" if not cyc or cyc[0] == -1 else f"{st.median(cyc):.0f}"
            ir = irs[i] if i < len(irs) else "-"
            name = NAMES[i] if i < len(NAMES) else f"call {i}"
            print(f"| {desc if i == 0 else ''} | {name} | {len(ns)} | {ir} | {fmt_range(ns)} | {ins_s} | {cyc_s} | {','.join(rcs) if i == 0 else ''} |")
        if v != VARIANTS[-1][0]:
            pass
    print()
