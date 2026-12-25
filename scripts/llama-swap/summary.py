import json, os, statistics as st, sys
from collections import defaultdict

out = sys.argv[1]
rows = [json.loads(l) for l in open(os.path.join(out, "load.ndjson")) if l.strip()]
g = defaultdict(list)
rss = defaultdict(list)
for r in rows:
    lab = r["label"]
    head, scen = lab.split("|")
    _, side, var = head.split("/")
    if scen == "rss_kb":
        rss[(side, var)].append(r["rss_kb"])
        continue
    g[(scen, side, var)].append(r)


def med(rs, k):
    v = [x[k] for x in rs]
    return st.median(v), min(v), max(v)


print("## load (median of per-round values; [min-max] across rounds)\n")
print("| scenario | side/variant | lat p50 ms | lat p99 ms | ttft p50 ms | rps | errors |")
print("|---|---|---|---|---|---|---|")
for key in sorted(g):
    rs = g[key]
    p50 = med(rs, "lat_p50"); p99 = med(rs, "lat_p99"); t = med(rs, "ttft_p50"); rps = med(rs, "rps")
    errs = sum(x["errors"] for x in rs)
    print(f"| {key[0]} | {key[1]}/{key[2]} | {p50[0]:.3f} [{p50[1]:.3f}-{p50[2]:.3f}] | {p99[0]:.3f} | {t[0]:.3f} | {rps[0]:.0f} [{rps[1]:.0f}-{rps[2]:.0f}] | {errs} |")
print()
for k, v in sorted(rss.items()):
    print(f"- RSS after load {k[0]}/{k[1]}: {st.median(v)/1024:.1f} MB ({', '.join(str(x//1024) for x in v)})")

sw = [json.loads(l) for l in open(os.path.join(out, "swap.ndjson")) if l.strip()]
if sw:
    print("\n## model swap latency (every request switches model; seconds)\n")
    print("| side | upstream loading time | median | min | max | n |")
    print("|---|---|---|---|---|---|")
    gg = defaultdict(list)
    for r in sw:
        gg[(r["side"], r["load"])].append(r["secs"])
    for k in sorted(gg, key=lambda k: (k[0], int(''.join(c for c in k[1] if c.isdigit()) or 0))):
        v = gg[k]
        print(f"| {k[0]} | {k[1]} | {st.median(v):.3f} | {min(v):.3f} | {max(v):.3f} | {len(v)} |")
