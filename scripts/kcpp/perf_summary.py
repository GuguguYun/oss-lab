#!/usr/bin/env python3
"""Pool perf_ttft.py outputs (/tmp/kcpp-perf/<side>-r<round>.json) into a markdown table of medians."""
import glob
import json
import os
import statistics
import sys

d = sys.argv[1]
sides = sys.argv[2:]
by = {}
for f in glob.glob(os.path.join(d, "*.json")):
    j = json.load(open(f))
    side = j["label"]
    for case, v in j["results"].items():
        for metric in ("ttft", "total"):
            if metric in v and v[metric].get("n"):
                by.setdefault((case, metric), {}).setdefault(side, []).append(v[metric]["median_ms"])
lines = ["| case | metric | " + " | ".join(sides) + " |", "|---|---|" + "---|" * len(sides)]
for (case, metric), row in sorted(by.items()):
    cells = []
    for s in sides:
        xs = row.get(s, [])
        cells.append(f"{statistics.median(xs):.0f} ms ({', '.join(f'{x:.0f}' for x in xs)})" if xs else "")
    lines.append(f"| {case} | {metric} | " + " | ".join(cells) + " |")
text = "Median of per-round medians (per-round medians in brackets):\n\n" + "\n".join(lines) + "\n"
print(text)
p = os.environ.get("GITHUB_STEP_SUMMARY")
if p:
    open(p, "a").write(text)
