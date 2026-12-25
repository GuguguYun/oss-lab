#!/usr/bin/env python3
"""Summarise a fake_openai.py request log: per-round framework overhead.

usage: gaps.py LABEL LOG_JSONL [LOG_JSONL ...]   (one log per repetition)
Overhead of round k = arrival of chat request k+1 - done of request k.
Prints the median over repetitions for rounds 1-5, 21-25 and the last 5,
the request body size growth and the total wall time.
"""
import json
import statistics
import sys

label, logs = sys.argv[1], sys.argv[2:]
runs = []
for path in logs:
    rows = [json.loads(l) for l in open(path) if l.strip()]
    rows = [r for r in rows if r["path"].rstrip("/").endswith("/chat/completions")]
    rows.sort(key=lambda r: r["arrive"])
    gaps = [(rows[i + 1]["arrive"] - rows[i]["done"]) * 1000 for i in range(len(rows) - 1)]
    runs.append({"gaps": gaps, "bytes": [r["bytes"] for r in rows], "n": len(rows),
                 "total": (rows[-1]["done"] - rows[0]["arrive"]) if rows else 0,
                 "other": 0})
n = min(r["n"] for r in runs)
med = [statistics.median(r["gaps"][i] for r in runs) for i in range(n - 1)]


def seg(a, b):
    s = med[a:b]
    return statistics.median(s) if s else float("nan")


print(f"### {label}\n")
print(f"{len(runs)} repetitions, {n} model requests each; per-round overhead = gap between a model reply and the next model request (ms, median over repetitions).\n")
print("| rounds 1-5 | rounds 21-25 | last 5 rounds | sum of all gaps | request bytes first / last | total wall s |")
print("|---|---|---|---|---|---|")
tot = statistics.median(sum(r["gaps"]) for r in runs)
print(f"| {seg(0,5):.1f} | {seg(20,25):.1f} | {seg(n-6,n-1):.1f} | {tot:.0f} | {runs[0]['bytes'][0]} / {runs[0]['bytes'][n-1]} | {statistics.median(r['total'] for r in runs):.2f} |")
print()
print("<details><summary>per-round gaps (ms)</summary>\n")
print(" ".join(f"{g:.1f}" for g in med))
print("\n</details>\n")
json.dump({"label": label, "median_gaps": med, "bytes": runs[0]["bytes"], "runs": runs}, open(f"/tmp/gaps-{label}.json", "w"))
