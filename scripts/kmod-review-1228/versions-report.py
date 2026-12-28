#!/usr/bin/env python3
"""Summarise versions-bench results: base vs head per __versions size.

usage: versions-report.py <workdir> <out.md> <out.png>
workdir holds once-{base,head}.tsv, cg-{base,head}/callgrind.out.*,
time-{base,head}-<round>.tsv, depmod-times.tsv
"""
import glob
import os
import re
import statistics as st
import sys

work, out_md, out_png = sys.argv[1:4]
BUILDS = ("base", "head")
BINS = [(0, 0), (1, 8), (9, 16), (17, 32), (33, 64), (65, 128), (129, 256),
        (257, 512), (513, 1024), (1025, 10**9)]


def label(lo, hi):
    if lo == hi:
        return str(lo)
    if hi >= 10**9:
        return f"{lo}+"
    return f"{lo}-{hi}"


def callgrind_ir(build):
    order = [l.rstrip("\n").split("\t") for l in open(f"{work}/once-{build}.tsv")]
    dumps = []
    for f in glob.glob(f"{work}/cg-{build}/callgrind.out.*"):
        m = re.search(r"\.(\d+)\.(\d+)$", f)
        if m:
            dumps.append((int(m.group(2)), f))
    dumps.sort()
    irs = []
    for _, f in dumps:
        ir = None
        for line in open(f):
            m = re.match(r"(summary|totals):\s+(\d+)", line)
            if m:
                ir = int(m.group(2))
        irs.append(ir)
    if len(irs) != len(order):
        print(f"{build}: {len(irs)} dumps for {len(order)} modules", file=sys.stderr)
    res = {}
    for row, ir in zip(order, irs):
        res[row[0]] = (int(row[1]), int(row[2]), ir)
    return res


def times(build):
    per = {}
    for f in sorted(glob.glob(f"{work}/time-{build}-*.tsv")):
        for line in open(f):
            p = line.rstrip("\n").split("\t")
            if len(p) < 6:
                continue
            per.setdefault(p[0], []).append(float(p[3]))
    return {k: st.median(v) for k, v in per.items()}, len(glob.glob(f"{work}/time-{build}-*.tsv"))


cg = {b: callgrind_ir(b) for b in BUILDS}
tm = {}
rounds = 0
for b in BUILDS:
    tm[b], rounds = times(b)

mods = []
for path, (nver, ndeps, ir_b) in cg["base"].items():
    h = cg["head"].get(path)
    if h is None or ir_b is None or h[2] is None:
        continue
    if path not in tm["base"] or path not in tm["head"]:
        continue
    mods.append(dict(path=path, nver=max(nver, 0), ndeps=ndeps, nver_head=h[0],
                     ir_b=ir_b, ir_h=h[2], ns_b=tm["base"][path], ns_h=tm["head"][path]))

out = []
out.append(f"{len(mods)} modules, time = median of {rounds} rounds per build "
           "(each the best of 7 batches of >= 200 us), Ir = callgrind, one call\n")
nv = sorted(m["nver"] for m in mods)
q = lambda p: nv[min(len(nv) - 1, int(p * len(nv)))]
out.append(f"__versions entries per module: median {q(0.5)}, p10 {q(0.1)}, p90 {q(0.9)}, "
           f"p99 {q(0.99)}, max {nv[-1]}; modules with none: {sum(1 for x in nv if x == 0)}\n")
mismatch = sum(1 for m in mods if m["nver"] != max(m["nver_head"], 0))
out.append(f"entry count differs between builds for {mismatch} modules\n")
out.append("| `__versions` entries | modules | median entries | Ir before | Ir after | after/before (Ir) | ns before | ns after | after/before (time) |")
out.append("|---|---|---|---|---|---|---|---|---|")
rows = []
for lo, hi in BINS:
    sel = [m for m in mods if lo <= m["nver"] <= hi]
    if not sel:
        continue
    r_ir = st.median(m["ir_h"] / m["ir_b"] for m in sel)
    r_ns = st.median(m["ns_h"] / m["ns_b"] for m in sel)
    rows.append((label(lo, hi), lo, hi, len(sel), r_ir, r_ns))
    out.append(f"| {label(lo, hi)} | {len(sel)} | {st.median(m['nver'] for m in sel):.0f} | "
               f"{st.median(m['ir_b'] for m in sel):.0f} | {st.median(m['ir_h'] for m in sel):.0f} | "
               f"{r_ir:.3f} | {st.median(m['ns_b'] for m in sel):.0f} | "
               f"{st.median(m['ns_h'] for m in sel):.0f} | {r_ns:.3f} |")
tot = lambda k: sum(m[k] for m in mods)
out.append(f"| all | {len(mods)} | {q(0.5)} | sum {tot('ir_b')} | sum {tot('ir_h')} | "
           f"{tot('ir_h') / tot('ir_b'):.3f} | sum {tot('ns_b') / 1e6:.1f} ms | "
           f"sum {tot('ns_h') / 1e6:.1f} ms | {tot('ns_h') / tot('ns_b'):.3f} |")
out.append("")
worst = sorted(mods, key=lambda m: m["ir_h"] / m["ir_b"], reverse=True)[:8]
out.append("largest Ir after/before:\n")
out.append("| module | entries | undefined symbols | Ir before | Ir after |")
out.append("|---|---|---|---|---|")
for m in worst:
    out.append(f"| {os.path.basename(m['path'])} | {m['nver']} | {m['ndeps']} | {m['ir_b']} | {m['ir_h']} |")
out.append("")
best = sorted(mods, key=lambda m: m["nver"], reverse=True)[:8]
out.append("most entries:\n")
out.append("| module | entries | Ir before | Ir after | ns before | ns after |")
out.append("|---|---|---|---|---|---|")
for m in best:
    out.append(f"| {os.path.basename(m['path'])} | {m['nver']} | {m['ir_b']} | {m['ir_h']} | "
               f"{m['ns_b']:.0f} | {m['ns_h']:.0f} |")
out.append("")
with open(f"{work}/per-module.tsv", "w") as f:
    f.write("module\tentries\tundef\tir_before\tir_after\tns_before\tns_after\n")
    for m in sorted(mods, key=lambda m: m["nver"]):
        f.write(f"{m['path']}\t{m['nver']}\t{m['ndeps']}\t{m['ir_b']}\t{m['ir_h']}\t"
                f"{m['ns_b']:.1f}\t{m['ns_h']:.1f}\n")
open(out_md, "w").write("\n".join(out) + "\n")
print("\n".join(out))

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt

SURF, INK, INK2, GRID = "#fcfcfb", "#0b0b0b", "#52514e", "#e4e3df"
BLUE, ORANGE = "#2a78d6", "#eb6834"
plt.rcParams.update({"font.size": 10, "axes.edgecolor": INK2, "axes.labelcolor": INK2,
                     "xtick.color": INK2, "ytick.color": INK2, "text.color": INK})
fig, (a1, a2) = plt.subplots(1, 2, figsize=(11, 4.2), facecolor=SURF,
                             gridspec_kw={"width_ratios": [1, 1.25]})
for a in (a1, a2):
    a.set_facecolor(SURF)
    a.grid(True, color=GRID, linewidth=0.8)
    a.set_axisbelow(True)
    for s in ("top", "right"):
        a.spines[s].set_visible(False)
labels = [r[0] for r in rows]
a1.bar(range(len(rows)), [r[3] for r in rows], color=BLUE, width=0.8, edgecolor=SURF, linewidth=2)
for i, r in enumerate(rows):
    a1.text(i, r[3], str(r[3]), ha="center", va="bottom", fontsize=8, color=INK2)
a1.set_xticks(range(len(rows)), labels, rotation=40, ha="right")
a1.set_xlabel("__versions entries per module")
a1.set_ylabel("modules")
a1.set_title("How many entries real modules have", loc="left", fontsize=11)

xs = [max(m["nver"], 0.7) for m in mods]
a2.scatter(xs, [m["ir_h"] / m["ir_b"] for m in mods], s=6, color=BLUE, alpha=0.25,
           linewidths=0, label="one module (instructions)")
mid = [(st.median(m["nver"] for m in mods if r[1] <= m["nver"] <= r[2]) or 0.7, r[4], r[5])
       for r in rows]
a2.plot([max(x, 0.7) for x, _, _ in mid], [y for _, y, _ in mid], color=BLUE, linewidth=2,
        marker="o", markersize=6, label="median per bin (instructions)")
a2.plot([max(x, 0.7) for x, _, _ in mid], [z for _, _, z in mid], color=ORANGE, linewidth=2,
        marker="s", markersize=6, label="median per bin (time)")
a2.axhline(1.0, color=INK2, linewidth=1, linestyle="--")
a2.set_xscale("symlog", linthresh=1)
a2.set_yscale("log")
a2.set_xlabel("__versions entries per module")
a2.set_ylabel("after / before (lower is faster)")
a2.set_title("Cost of reading the dependency symbols, after / before", loc="left", fontsize=11)
a2.legend(frameon=False, fontsize=8, loc="lower left")
fig.tight_layout()
fig.savefig(out_png, dpi=150, facecolor=SURF)
