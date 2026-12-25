"""Summarize a V8 .cpuprofile: top functions by self time and by inclusive time. usage: cpuprof_top.py <file> [n]"""
import json, sys
from collections import defaultdict

p = json.load(open(sys.argv[1]))
n = int(sys.argv[2]) if len(sys.argv) > 2 else 30
nodes = {x["id"]: x for x in p["nodes"]}
parent = {}
for x in p["nodes"]:
    for c in x.get("children", []):
        parent[c] = x["id"]
dt = defaultdict(float)
for sid, d in zip(p["samples"], p["timeDeltas"]):
    dt[sid] += d / 1000.0  # ms


def name(x):
    cf = x["callFrame"]
    url = cf.get("url", "").split("/node_modules/")[-1].split("/server/")[-1]
    return f'{cf.get("functionName") or "(anon)"} {url}:{cf.get("lineNumber", -1) + 1}'


self_t = defaultdict(float)
incl_t = defaultdict(float)
for nid, t in dt.items():
    self_t[name(nodes[nid])] += t
    seen = set()
    cur = nid
    while cur is not None:
        k = name(nodes[cur])
        if k not in seen:
            incl_t[k] += t
            seen.add(k)
        cur = parent.get(cur)
total = sum(dt.values())
print(f"total sampled {total:.0f} ms")
print("\n-- self time --")
for k, v in sorted(self_t.items(), key=lambda kv: -kv[1])[:n]:
    print(f"{v:9.1f} ms {100*v/total:5.1f}%  {k}")
print("\n-- inclusive time --")
for k, v in sorted(incl_t.items(), key=lambda kv: -kv[1])[:n]:
    print(f"{v:9.1f} ms {100*v/total:5.1f}%  {k}")
