import json, os, statistics as st, sys
from collections import defaultdict

out = sys.argv[1]
rows = [json.loads(l) for l in open(os.path.join(out, "res.ndjson")) if l.strip().startswith("{")]
imp = defaultdict(list); init = defaultdict(list); calls = defaultdict(list)
for r in rows:
    if "import" in r:
        imp[r["import"]].append(r["s"])
    elif "pricing" in r:
        init[r["pricing"]].append(r)
    elif "scen" in r:
        calls[(r["scen"], r["mode"])].append(r)

print("## import time (cold process, 10 runs)\n")
for k, v in imp.items():
    print(f"- `import {k}`: median {st.median(v)*1000:.0f} ms (min {min(v)*1000:.0f}, max {max(v)*1000:.0f})")
print("\n## openlit.init() wall time\n")
print("| pricing source | runs | init median s | min | max |")
print("|---|---|---|---|---|")
for k, v in init.items():
    xs = [x["init_s"] for x in v]
    print(f"| {k} | {len(xs)} | {st.median(xs):.3f} | {min(xs):.3f} | {max(xs):.3f} |")
print("\n## per-call time, OpenAI client -> fakellm (ms; median over rounds of per-round median; [min-max])\n")
print("| scenario | mode | lat p50 | lat mean | lat p99 | ttft p50 |")
print("|---|---|---|---|---|---|")
for k in sorted(calls):
    v = calls[k]
    def m(key):
        xs = [x[key] for x in v]
        return f"{st.median(xs):.3f} [{min(xs):.3f}-{max(xs):.3f}]"
    print(f"| {k[0]} | {k[1]} | {m('lat_p50')} | {m('lat_mean')} | {m('lat_p99')} | {m('ttft_p50')} |")
top = os.path.join(out, "importtime-top.txt")
if os.path.exists(top):
    print("\n<details><summary>python -X importtime -c 'import openlit' (top cumulative)</summary>\n\n```")
    print(open(top).read())
    print("```\n</details>")
