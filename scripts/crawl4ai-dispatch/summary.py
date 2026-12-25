"""Markdown summary for crawl4ai-dispatch-ab.yml. Usage: python summary.py RESDIR LABELSFILE"""
import collections
import filecmp
import json
import os
import statistics as st
import sys

res, labels = sys.argv[1], [x.strip() for x in open(sys.argv[2]) if x.strip()]
base = labels[0]


def rows(name):
    p = os.path.join(res, name)
    if not os.path.exists(p):
        return []
    out = []
    for line in open(p):
        label, _, js = line.partition(" ")
        out.append((label, json.loads(js)))
    return out


micro = rows("micro.txt")
if micro:
    print("\n### One `_update_queue_priorities` pass (ms, median of the reps, min–max)\n")
    sizes = sorted({r["n"] for l, r in micro if r["kind"] == "pass"})
    print("| queue length | " + " | ".join(labels) + " |")
    print("|---" * (len(labels) + 1) + "|")
    for n in sizes:
        cells = []
        for l in labels:
            r = next((r for ll, r in micro if ll == l and r["kind"] == "pass" and r["n"] == n), None)
            cells.append(f"{r['median_ms']:.2f} ({r['min_ms']:.2f}–{r['max_ms']:.2f})" if r else "–")
        print(f"| {n} | " + " | ".join(cells) + " |")
    orders = {l: r["order_sha"] for l, r in micro if r["kind"] == "order"}
    print(f"\nFrozen-clock order check (5000 mixed items): {orders} -> "
          + ("**same**" if len(set(orders.values())) == 1 else "**DIFFERENT**"))

sim = rows("sim.txt")
if sim:
    print("\n### Fake crawler + fake clock (requeues, fairness_timeout crossed)\n")
    print("| URLs | mode | ref | crawl_url calls | requeued | results (succeeded, distinct) | wall s | sequence sha | same as " + base + " |")
    print("|---|---|---|---|---|---|---|---|---|")
    for l, r in sim:
        mode = "stream" if r["stream"] else "list"
        same = filecmp.cmp(os.path.join(res, f"sim-{l}-{r['n']}-{mode}.txt"),
                           os.path.join(res, f"sim-{base}-{r['n']}-{mode}.txt"), shallow=False)
        print(f"| {r['n']} | {mode} | {l} | {r['crawl_url_calls']} | {r['requeued']} | "
              f"{r.get('results')} ({r.get('succeeded')}, {r.get('distinct_succeeded')}) | {r['wall_s']:.2f} | "
              f"{r['seq_sha']} | {'yes' if same else '**NO**'} |")

p = os.path.join(res, "ab.jsonl")
if os.path.exists(p):
    ab = [json.loads(x) for x in open(p)]
    by = collections.defaultdict(list)
    for x in ab:
        if x["r"]:
            by[(x["r"]["n"], x["label"])].append(x)
    print("\n### arun_many, local nginx, HTTP strategy, MemoryAdaptiveDispatcher(max_session_permit=20)\n")
    print("| URLs | ref | runs | ok | wall s median (min–max) | vs " + base + " | CPU s median (min–max) | CPU ms/URL | max RSS MB |")
    print("|---|---|---|---|---|---|---|---|---|")
    for n in sorted({k[0] for k in by}):
        bw = st.median([x["r"]["wall_s"] for x in by.get((n, base), [])] or [float("nan")])
        for l in labels:
            xs = by.get((n, l), [])
            if not xs:
                continue
            w = [x["r"]["wall_s"] for x in xs]
            c = [x["r"]["cpu_s"] for x in xs]
            print(f"| {n} | {l} | {len(xs)} | {min(x['r']['ok'] for x in xs)}/{n} | {st.median(w):.2f} ({min(w):.2f}–{max(w):.2f}) | "
                  f"{(st.median(w) / bw - 1) * 100:+.1f}% | {st.median(c):.2f} ({min(c):.2f}–{max(c):.2f}) | "
                  f"{st.median(c) / n * 1000:.2f} | {max(x['r']['maxrss_mb'] for x in xs)} |")
    print("\nPer run (round, ref, wall s, dequeue-order sha, output sha):\n")
    print("| URLs | round | ref | wall s | dequeued | order sha | output sha |")
    print("|---|---|---|---|---|---|---|")
    for x in ab:
        r = x["r"]
        if r:
            print(f"| {r['n']} | {x['round']} | {x['label']} | {r['wall_s']:.2f} | {r['dequeued']} | {r['order_sha']} | {r['out_sha']} |")
    for n in sorted({k[0] for k in by}):
        o = {x["r"]["order_sha"] for k, xs in by.items() if k[0] == n for x in xs}
        u = {x["r"]["out_sha"] for k, xs in by.items() if k[0] == n for x in xs}
        print(f"\n{n} URLs: dequeue order {'**identical in every run**' if len(o) == 1 else '**differs** ' + str(o)}; "
              f"per-URL output {'**identical in every run**' if len(u) == 1 else '**differs** ' + str(u)}")
