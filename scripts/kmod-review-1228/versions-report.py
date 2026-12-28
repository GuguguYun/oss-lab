#!/usr/bin/env python3
"""Summarise versions-bench results per __versions size, for several builds.

usage: versions-report.py <workdir> <out.md> <out.png> <build=label>...
(the first build is the baseline)
workdir holds once-<build>.tsv, cg-<build>/callgrind.out.<pid>.<n>,
time-<build>-<round>.tsv
"""
import glob
import os
import re
import statistics as st
import sys

work, out_md, out_png = sys.argv[1:4]
BUILDS = [a.split("=", 1) for a in sys.argv[4:]]
base = BUILDS[0][0]
BINS = [(1, 4), (5, 8), (9, 16), (17, 24), (25, 31), (32, 48), (49, 64), (65, 128),
        (129, 256), (257, 512), (513, 1024), (1025, 10**9)]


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
        sys.exit(f"{build}: {len(irs)} dumps for {len(order)} modules")
    return {row[0]: (int(row[1]), int(row[2]), ir) for row, ir in zip(order, irs)}


def times(build):
    per = {}
    files = sorted(glob.glob(f"{work}/time-{build}-*.tsv"))
    for f in files:
        for line in open(f):
            p = line.rstrip("\n").split("\t")
            if len(p) >= 6:
                per.setdefault(p[0], []).append(float(p[3]))
    return {k: st.median(v) for k, v in per.items()}, len(files)


cg = {b: callgrind_ir(b) for b, _ in BUILDS}
tm, rounds = {}, 0
for b, _ in BUILDS:
    tm[b], rounds = times(b)

mods = []
for path, (nver, ndeps, _) in cg[base].items():
    m = dict(path=path, nver=max(nver, 0), ndeps=ndeps)
    for b, _ in BUILDS:
        m["ir_" + b] = cg[b][path][2]
        m["ns_" + b] = tm[b][path]
    mods.append(m)

out = [f"{len(mods)} modules. time: median of {rounds} rounds per build, each round the best "
       "of 7 batches of >= 200 us of calls on the same module; Ir: callgrind, one call.", ""]
nv = sorted(m["nver"] for m in mods)
q = lambda p: nv[min(len(nv) - 1, int(p * len(nv)))]
out.append(f"`__versions` entries per module: median {q(0.5)}, p10 {q(0.1)}, p90 {q(0.9)}, "
           f"p99 {q(0.99)}, max {nv[-1]}; modules without any: {sum(1 for x in nv if x == 0)}")
out.append("")
hdr = "| entries | modules |"
sep = "|---|---|"
for b, lab in BUILDS:
    hdr += f" ns {lab} |"
    sep += "---|"
for b, lab in BUILDS[1:]:
    hdr += f" {lab} / {BUILDS[0][1]} (time) | {lab} / {BUILDS[0][1]} (Ir) |"
    sep += "---|---|"
out += [hdr, sep]
rows = []
for lo, hi in BINS:
    sel = [m for m in mods if lo <= m["nver"] <= hi]
    if not sel:
        continue
    line = f"| {label(lo, hi)} | {len(sel)} |"
    for b, _ in BUILDS:
        line += f" {st.median(m['ns_' + b] for m in sel):.0f} |"
    for b, _ in BUILDS[1:]:
        line += (f" {st.median(m['ns_' + b] / m['ns_' + base] for m in sel):.2f} |"
                 f" {st.median(m['ir_' + b] / m['ir_' + base] for m in sel):.2f} |")
    out.append(line)
line = f"| all, sum | {len(mods)} |"
for b, _ in BUILDS:
    line += f" {sum(m['ns_' + b] for m in mods) / 1e6:.1f} ms |"
for b, _ in BUILDS[1:]:
    line += (f" {sum(m['ns_' + b] for m in mods) / sum(m['ns_' + base] for m in mods):.2f} |"
             f" {sum(m['ir_' + b] for m in mods) / sum(m['ir_' + base] for m in mods):.2f} |")
out.append(line)
out.append("")
for b, lab in BUILDS[1:]:
    worse = [m for m in mods if m["ir_" + b] > m["ir_" + base]]
    out.append(f"- {lab}: {len(worse)} modules with more instructions than {BUILDS[0][1]}"
               + (f", largest ratio {max(m['ir_' + b] / m['ir_' + base] for m in worse):.2f}"
                  f" ({max(m['ir_' + b] - m['ir_' + base] for m in worse)} Ir more at most)"
                  if worse else ""))
out.append("")
out.append("by exact entry count (median ns per call):")
out.append("")
out.append("| entries | modules | " + " | ".join(lab for _, lab in BUILDS) + " |")
out.append("|---|---|" + "---|" * len(BUILDS))
for n in range(1, 41):
    sel = [m for m in mods if m["nver"] == n]
    if sel:
        out.append(f"| {n} | {len(sel)} | " + " | ".join(
            f"{st.median(m['ns_' + b] for m in sel):.0f}" for b, _ in BUILDS) + " |")
out.append("")
with open(f"{work}/per-module.tsv", "w") as f:
    f.write("module\tentries\tundef\t" + "\t".join(f"ir_{b}\tns_{b}" for b, _ in BUILDS) + "\n")
    for m in sorted(mods, key=lambda m: m["nver"]):
        f.write(f"{m['path']}\t{m['nver']}\t{m['ndeps']}\t" +
                "\t".join(f"{m['ir_' + b]}\t{m['ns_' + b]:.1f}" for b, _ in BUILDS) + "\n")
open(out_md, "w").write("\n".join(out) + "\n")
print("\n".join(out))

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt

SURF, INK, INK2, GRID = "#fcfcfb", "#0b0b0b", "#52514e", "#e4e3df"
COLORS = ["#2a78d6", "#eb6834", "#1baf7a"]
STYLES = ["-", "--", "-"]
MARKERS = ["o", "s", "^"]
plt.rcParams.update({"font.size": 10, "axes.edgecolor": INK2, "axes.labelcolor": INK2,
                     "xtick.color": INK2, "ytick.color": INK2, "text.color": INK})
fig, (a1, a2) = plt.subplots(1, 2, figsize=(12, 4.4), facecolor=SURF,
                             gridspec_kw={"width_ratios": [1, 1.35]})
for a in (a1, a2):
    a.set_facecolor(SURF)
    a.grid(True, color=GRID, linewidth=0.8)
    a.set_axisbelow(True)
    for s in ("top", "right"):
        a.spines[s].set_visible(False)

hb = [(lo, hi, sum(1 for m in mods if lo <= m["nver"] <= hi)) for lo, hi in BINS]
hb = [h for h in hb if h[2]]
a1.bar(range(len(hb)), [h[2] for h in hb], color=COLORS[0], width=0.8, edgecolor=SURF, linewidth=2)
for i, h in enumerate(hb):
    a1.text(i, h[2], str(h[2]), ha="center", va="bottom", fontsize=8, color=INK2)
a1.set_xticks(range(len(hb)), [label(h[0], h[1]) for h in hb], rotation=40, ha="right")
a1.set_xlabel("__versions entries")
a1.set_ylabel("modules")
a1.set_title(f"{len(mods)} modules by number of __versions entries", loc="left", fontsize=11)

pts = sorted({m["nver"] for m in mods})
groups = []
for n in pts:
    if n <= 40:
        groups.append((n, n))
lo = 41
while lo <= nv[-1]:
    hi = int(lo * 1.4)
    groups.append((lo, hi))
    lo = hi + 1
for k, (b, lab) in enumerate(BUILDS):
    xs, ys = [], []
    for lo, hi in groups:
        sel = [m for m in mods if lo <= m["nver"] <= hi]
        if len(sel) >= 3:
            xs.append(st.median(m["nver"] for m in sel))
            ys.append(st.median(m["ns_" + b] for m in sel) / 1000)
    a2.plot(xs, ys, color=COLORS[k], linestyle=STYLES[k], linewidth=2, marker=MARKERS[k],
            markersize=4, label=lab)
a2.set_xscale("log")
a2.set_yscale("log")
a2.set_xlabel("__versions entries")
a2.set_ylabel("µs per call (median)")
a2.set_title("kmod_module_get_dependency_symbols(), ELF already loaded", loc="left", fontsize=11)
a2.legend(frameon=False, fontsize=9, loc="upper left")
fig.tight_layout()
fig.savefig(out_png, dpi=150, facecolor=SURF)
