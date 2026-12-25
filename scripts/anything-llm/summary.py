import json, os, statistics as st, sys
from collections import defaultdict

out = sys.argv[1]
rows = [json.loads(l) for l in open(os.path.join(out, "load.ndjson")) if l.strip().startswith("{")]
g = defaultdict(list); srv = defaultdict(list)
for r in rows:
    head, scen = r["label"].split("|")
    side = head.split("/")[1]
    if side == "server":
        srv[scen].append(r)
    else:
        g[(scen, side)].append(r)
for k, v in srv.items():
    if k == "startup":
        print(f"- startup to /api/ping: {st.median([x['startup_ms'] for x in v])} ms ({[x['startup_ms'] for x in v]}), RSS {st.median([x['rss_kb'] for x in v])//1024} MB")
    else:
        print(f"- RSS after the run: {st.median([x['rss_kb'] for x in v])//1024} MB")
print("\n| scenario | side | lat p50 ms | lat p99 ms | ttft p50 ms | req/s | errors |")
print("|---|---|---|---|---|---|---|")
for k in sorted(g):
    v = g[k]
    def m(key, f="{:.2f}"):
        xs = [x[key] for x in v]
        return f"{f.format(st.median(xs))} [{f.format(min(xs))}-{f.format(max(xs))}]"
    print(f"| {k[0]} | {k[1]} | {m('lat_p50')} | {m('lat_p99')} | {m('ttft_p50')} | {m('rps', '{:.0f}')} | {sum(x['errors'] for x in v)} |")
