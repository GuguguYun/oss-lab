#!/usr/bin/env python3
"""Summarise avante perf_init.lua JSON results as markdown (one or more labelled files)."""
import json
import sys

files = [a.split("=", 1) for a in sys.argv[1:]]
for label, path in files:
    d = json.load(open(path))
    print(f"\n### {label}\n")
    if d.get("log"):
        bad = [l for l in d["log"] if "fail" in l]
        for l in bad:
            print(f"- {l}")
    print("| turn | result buffer lines | wall ms | Neovim CPU ms | update_content calls | ms per call (avg / max) | get_history_lines ms total | update_buffer_lines ms total | history writes | loop lateness max / p99 / total ms |")
    print("|---|---|---|---|---|---|---|---|---|---|")
    for r in d["turns"]:
        s = r["stats"]
        u = s.get("update_content", {"n": 0, "total": 0, "max": 0})
        g = s.get("get_history_lines", {"total": 0})
        b = s.get("update_buffer_lines", {"total": 0})
        w = s.get("history_write", {"n": 0})
        n = u["n"] or 1
        if r["turn"] in (1, 2, 3, 5) or r["turn"] % 5 == 0 or r is d["turns"][-1]:
            print(f"| {r['turn']} | {r['result_lines']} | {r['wall_ms']:.0f} | {r['cpu_ms']:.0f} | {u['n']} | {u['total']/n:.1f} / {u['max']:.1f} | {g['total']:.0f} | {b['total']:.0f} | {w['n']} | {r['late_max']:.0f} / {r['late_p99']:.0f} / {r['late_total']:.0f} |")
