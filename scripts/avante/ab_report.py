#!/usr/bin/env python3
"""Summarise avante ab_init.lua results as markdown.

Arguments: <variant>=<json> ..., one per run; a variant given several times (rounds)
is reported as median (min-max) over its runs.
"""
import json
import statistics
import sys
from collections import OrderedDict

runs = OrderedDict()
for arg in sys.argv[1:]:
    label, path = arg.split("=", 1)
    runs.setdefault(label, []).append(json.load(open(path)))


def med(xs):
    xs = [x for x in xs if x is not None]
    if not xs:
        return "-"
    m = statistics.median(xs)
    if len(xs) == 1:
        return f"{m:.1f}" if m < 100 else f"{m:.0f}"
    fmt = (lambda v: f"{v:.1f}") if max(xs) < 100 else (lambda v: f"{v:.0f}")
    return f"{fmt(m)} ({fmt(min(xs))}–{fmt(max(xs))})"


def turn(d, t):
    for r in d["turns"]:
        if r["turn"] == t:
            return r
    return None


def stat(r, key, field):
    if r is None:
        return None
    s = r["stats"].get(key)
    if not s:
        return 0
    if field == "avg":
        return s["total"] / s["n"] if s["n"] else 0
    return s[field]


labels = list(runs)
n_turns = max(len(d["turns"]) for ds in runs.values() for d in ds)
show = [t for t in (1, 5, 10, 15, 20, 30, 40) if t <= n_turns]
if n_turns not in show:
    show.append(n_turns)

for label in labels:
    ds = runs[label]
    bad = [l for d in ds for l in d.get("log", []) if "fail" in l or "did not finish" in l]
    for l in bad:
        print(f"- {label}: {l}")

print(f"\nRuns per variant: {', '.join(f'{l} {len(runs[l])}' for l in labels)}. Median over the runs (min–max).\n")

metrics = [
    ("result buffer lines", lambda r: r and r["result_lines"]),
    ("update_content ms per call", lambda r: stat(r, "update_content", "avg")),
    ("update_content calls", lambda r: stat(r, "update_content", "n")),
    ("messages rendered from scratch", lambda r: stat(r, "render_message", "n")),
    ("get_history_lines ms (turn total)", lambda r: stat(r, "get_history_lines", "total")),
    ("update_buffer_lines ms (turn total)", lambda r: stat(r, "update_buffer_lines", "total")),
    ("Neovim CPU ms per turn", lambda r: r and r["cpu_ms"]),
    ("wall ms per turn", lambda r: r and r["wall_ms"]),
    ("loop lateness max ms", lambda r: r and r["late_max"]),
    ("loop lateness p99 ms", lambda r: r and r["late_p99"]),
    ("render_state calls", lambda r: stat(r, "render_state", "n")),
    ("render_state ms (turn total)", lambda r: stat(r, "render_state", "total")),
    ("extmarks in the result highlight namespace", lambda r: r and r.get("marks")),
    ("of them drawing nothing (empty or inverted range)", lambda r: r and r.get("empty_marks")),
]

for t in show:
    print(f"\n#### turn {t}\n")
    print("| metric | " + " | ".join(labels) + " |")
    print("|---|" + "---|" * len(labels))
    for name, f in metrics:
        cells = [med([f(turn(d, t)) for d in runs[l]]) for l in labels]
        print(f"| {name} | " + " | ".join(cells) + " |")

print("\n#### after the last turn, idle\n")
print("| metric | " + " | ".join(labels) + " |")
print("|---|" + "---|" * len(labels))
idle = [
    ("idle ms", lambda i: i["ms"]),
    ("Neovim CPU ms", lambda i: i["cpu_ms"]),
    ("render_state calls", lambda i: i["stats"].get("render_state", {"n": 0})["n"]),
    ("loop lateness max ms", lambda i: i["late_max"]),
]
for name, f in idle:
    cells = [med([f(d["idle"]) for d in runs[l] if d.get("idle")]) for l in labels]
    print(f"| {name} | " + " | ".join(cells) + " |")

checked = [(l, d) for l in labels for d in runs[l] if d.get("check", {}).get("calls")]
if checked:
    print("\n#### checks (every update_buffer_lines call vs. a full rewrite of the same lines)\n")
    print("| run | updates checked | text mismatches | highlight mismatches |")
    print("|---|---|---|---|")
    for l, d in checked:
        c = d["check"]
        print(f"| {l} | {c['calls']} | {c['text_mismatch']} | {c['hl_mismatch']} |")
        for e in c.get("examples", []):
            print(f"\n- {l}: `{e}`")
    texts = {l: [r.get("text") for r in runs[l][0]["turns"]] for l in labels if runs[l][0]["turns"][0].get("text")}
    if len(texts) > 1:
        ref = labels[0]
        print(f"\nResult buffer after each turn (dates normalized), compared with {ref}:\n")
        for l in texts:
            if l == ref:
                continue
            same = sum(1 for a, b in zip(texts[ref], texts[l]) if a == b)
            print(f"- {l}: {same} of {min(len(texts[ref]), len(texts[l]))} turns identical")
