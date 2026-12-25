import json, os, statistics as st, sys
from collections import defaultdict

out = sys.argv[1]
rows = []
for l in open(os.path.join(out, "res.ndjson")):
    l = l.strip()
    if l.startswith("{"):
        try:
            rows.append(json.loads(l))
        except Exception:
            print("bad line:", l[:200])
imp = [r["import_s"] for r in rows if "import_s" in r and "mode" not in r]
init = defaultdict(list); gen = defaultdict(list)
for r in rows:
    if r.get("mode") == "init":
        init[r["cfg"]].append(r)
    elif r.get("mode") in ("gen", "direct"):
        gen[(r.get("cfg", "direct"), r["c"])].append(r)
    elif "calls_cfg" in r:
        print(f"- upstream calls for 30 requests with {r['calls_cfg']}: {r['stats']}")
if imp:
    print(f"\n- `from nemoguardrails import LLMRails, RailsConfig`: median {st.median(imp)*1000:.0f} ms over {len(imp)} cold runs")
print("\n| config | import s | RailsConfig.from_path s | LLMRails() s |")
print("|---|---|---|---|")
for k, v in init.items():
    print(f"| {k} | {st.median([x['import_s'] for x in v]):.3f} | {st.median([x['config_s'] for x in v]):.3f} | {st.median([x['llmrails_s'] for x in v]):.3f} |")
print("\n## per request (fakellm answers at once; ms, median over rounds [min-max])\n")
print("| config | concurrency | lat p50 | lat p99 | req/s |")
print("|---|---|---|---|---|")
for k in sorted(gen, key=lambda k: (k[1], k[0])):
    v = gen[k]
    def m(key, f="{:.2f}"):
        xs = [x[key] for x in v]
        return f"{f.format(st.median(xs))} [{f.format(min(xs))}-{f.format(max(xs))}]"
    print(f"| {k[0]} | {k[1]} | {m('lat_p50')} | {m('lat_p99')} | {m('rps', '{:.0f}')} |")
for name in ("profile-plain.txt", "profile-selfcheck-io.txt", "importtime-top.txt"):
    p = os.path.join(out, name)
    if os.path.exists(p):
        print(f"\n<details><summary>{name}</summary>\n\n```")
        print(open(p).read()[:12000])
        print("```\n</details>")
