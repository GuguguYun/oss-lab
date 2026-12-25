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

for label, path in files:
    d = json.load(open(path))
    print(f"\n### {label}: where the rest of the CPU goes (ms per turn, calls in brackets)\n")
    print("| turn | CPU | update_content | add_history_messages (per streamed piece) | get_history_messages | render_state | tool buttons | treesitter foldexpr | not in these |")
    print("|---|---|---|---|---|---|---|---|---|")
    for r in d["turns"]:
        s = r["stats"]
        g = lambda k: s.get(k, {"n": 0, "total": 0})
        if r["turn"] in (1, 5, 10, 20, 30) or r is d["turns"][-1]:
            u, a, h, rs, tb, fx = g("update_content"), g("add_history_messages"), g("get_history_messages"), g("render_state"), g("render_tool_use_control_buttons"), g("foldexpr")
            rest = r["cpu_ms"] - u["total"] - a["total"] - rs["total"] - tb["total"] - fx["total"]
            print(f"| {r['turn']} | {r['cpu_ms']:.0f} | {u['total']:.0f} ({u['n']}) | {a['total']:.0f} ({a['n']}) | {h['total']:.0f} ({h['n']}) | {rs['total']:.0f} ({rs['n']}) | {tb['total']:.0f} ({tb['n']}) | {fx['total']:.0f} ({fx['n']}) | {rest:.0f} |")

for label, path in files:
    d = json.load(open(path))
    if d.get("idle"):
        i = d["idle"]
        rs = i["stats"].get("render_state", {"n": 0, "total": 0})
        print(f"\n- {label}: after the last turn, {i['ms']} ms idle: Neovim CPU {i['cpu_ms']:.0f} ms, render_state ran {rs['n']} times ({rs['total']:.0f} ms), loop lateness max {i['late_max']:.0f} ms")
    import os
    pf = path + ".profile.txt"
    if os.path.exists(pf):
        print(f"\n#### {label}: LuaJIT profile of one turn (top)\n")
        print("```")
        print("".join(open(pf).readlines()[:120]))
        print("```")
