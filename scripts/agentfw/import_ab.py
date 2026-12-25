#!/usr/bin/env python3
"""Alternate import timing of the same statements in two venvs.
usage: import_ab.py BASE_PY HEAD_PY RUNS -- STMT [STMT ...]"""
import statistics
import subprocess
import sys
import time

base, head, runs = sys.argv[1], sys.argv[2], int(sys.argv[3])
stmts = sys.argv[5:]


def wall(py, stmt):
    t = time.perf_counter()
    subprocess.run([py, "-c", stmt], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return (time.perf_counter() - t) * 1000


print(f"{runs} alternating runs per side after 2 warm-up runs (ms)\n")
print("| statement | base median | base min-max | head median | head min-max | change |")
print("|---|---|---|---|---|---|")
for stmt in stmts:
    for _ in range(2):
        wall(base, stmt), wall(head, stmt)
    b, h = [], []
    for _ in range(runs):
        b.append(wall(base, stmt))
        h.append(wall(head, stmt))
    mb, mh = statistics.median(b), statistics.median(h)
    print(f"| `{stmt}` | {mb:.0f} | {min(b):.0f}-{max(b):.0f} | {mh:.0f} | {min(h):.0f}-{max(h):.0f} | {100*(mh-mb)/mb:+.0f}% |")
    for name, py in (("base", base), ("head", head)):
        out = subprocess.run([py, "-c", stmt + "\nimport sys\nprint(len(sys.modules), 'mcp' in sys.modules, 'openai' in sys.modules)"],
                             capture_output=True, text=True).stdout.strip()
        print(f"\n{name}: modules / mcp loaded / openai loaded after `{stmt}`: {out}")
    print()
