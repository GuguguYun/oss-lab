import glob, json, os, statistics as st, sys
from collections import defaultdict

out = sys.argv[1]
rows = [json.loads(l) for l in open(os.path.join(out, "load.ndjson")) if l.strip()]
g = defaultdict(list); rss = defaultdict(list); sql = []
for r in rows:
    head, scen = r["label"].split("|")
    parts = head.split("/")
    if parts[0] == "sql":
        sql.append((parts[1], parts[2], scen, r["sql_per_req"]))
        continue
    _, side, var = parts
    if scen == "rss_kb":
        rss[(side, var)].append(r["rss_kb"]); continue
    g[(scen, side, var)].append(r)

if sql:
    print("## SQL statements per relay request (DEBUG=true, 50 requests after 5 warm-up)\n")
    print("| side | variant | non-stream | stream |")
    print("|---|---|---|---|")
    d = defaultdict(dict)
    for s, v, k, n in sql:
        d[(s, v)][k] = n
    for k, v in d.items():
        print(f"| {k[0]} | {k[1]} | {v.get('ns', '')} | {v.get('st', '')} |")
    print()
    for f in sorted(glob.glob(os.path.join(out, "sql-*.txt"))):
        print(f"<details><summary>{os.path.basename(f)}</summary>\n\n```")
        print(open(f).read()[:6000])
        print("```\n</details>\n")

def med(rs, k):
    v = [x[k] for x in rs]
    return st.median(v), min(v), max(v)

if g:
    print("## load (median of per-round values; [min-max] across rounds)\n")
    print("| scenario | side/variant | lat p50 ms | lat p99 ms | ttft p50 ms | ttft p99 ms | rps | errors |")
    print("|---|---|---|---|---|---|---|---|")
    for key in sorted(g):
        rs = g[key]
        p50 = med(rs, "lat_p50"); p99 = med(rs, "lat_p99"); t = med(rs, "ttft_p50"); t99 = med(rs, "ttft_p99"); rps = med(rs, "rps")
        errs = sum(x["errors"] for x in rs)
        print(f"| {key[0]} | {key[1]}/{key[2]} | {p50[0]:.3f} [{p50[1]:.3f}-{p50[2]:.3f}] | {p99[0]:.3f} | {t[0]:.3f} | {t99[0]:.3f} | {rps[0]:.0f} [{rps[1]:.0f}-{rps[2]:.0f}] | {errs} |")
    print()
    for k, v in sorted(rss.items()):
        print(f"- RSS after load {k[0]}/{k[1]}: {st.median(v)/1024:.1f} MB ({', '.join(str(x//1024) for x in v)})")
