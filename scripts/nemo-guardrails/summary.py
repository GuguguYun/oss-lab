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
imp = defaultdict(list); init = defaultdict(list); gen = defaultdict(list)
for r in rows:
    if "calls" in r:
        print(f"- upstream calls for 30 requests, {r['calls']}: {r['stats']} — last reply: {r['reply'][:90]}")
    elif "import_s" in r and "mode" not in r:
        imp[r["side"]].append(r["import_s"])
    elif r.get("mode") == "init":
        init[(r["side"], r["engine"], r["cfg"])].append(r)
    elif r.get("mode") == "direct":
        gen[("direct", "-", "-", r["c"])].append(r)
    elif r.get("mode") == "gen":
        gen[(r["side"], r["engine"], r["cfg"], r["c"])].append(r)
print()
for s, v in imp.items():
    print(f"- {s}: `from nemoguardrails import LLMRails, RailsConfig` median {st.median(v)*1000:.0f} ms over {len(v)} cold runs")
print("\n| side | engine | config | RailsConfig.from_path s | engine init s |")
print("|---|---|---|---|---|")
for k, v in sorted(init.items()):
    print(f"| {k[0]} | {k[1]} | {k[2]} | {st.median([x['config_s'] for x in v]):.3f} | {st.median([x['llmrails_s'] for x in v]):.3f} |")
print("\n## per request (fakellm answers at once; ms, median over rounds [min-max])\n")
print("| engine | config | concurrency | side | lat p50 | lat p99 | req/s |")
print("|---|---|---|---|---|---|---|")
for k in sorted(gen, key=lambda k: (k[3], k[1], k[2], k[0])):
    v = gen[k]
    def m(key, f="{:.2f}"):
        xs = [x[key] for x in v]
        return f"{f.format(st.median(xs))} [{f.format(min(xs))}-{f.format(max(xs))}]"
    print(f"| {k[1]} | {k[2]} | {k[3]} | {k[0]} | {m('lat_p50')} | {m('lat_p99')} | {m('rps', '{:.0f}')} |")
for name in sorted(os.listdir(out)):
    if name.startswith("profile-") or name == "importtime-top.txt":
        print(f"\n<details><summary>{name}</summary>\n\n```")
        print(open(os.path.join(out, name)).read()[:9000])
        print("```\n</details>")
