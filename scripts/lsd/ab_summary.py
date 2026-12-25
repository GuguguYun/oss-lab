"""Summarise ab.sh output: per (side, case) the median of the per-round medians, and the spread."""
import glob, json, os, re, statistics, sys
out = sys.argv[1]
sides = sys.argv[2].split()
rows = {}
for p in glob.glob(os.path.join(out, "r*-*.json")):
    m = re.match(r"r(\d+)-(.*)\.json$", os.path.basename(p))
    key = m.group(2)
    res = json.load(open(p))["results"][0]
    rows.setdefault(key, []).append(statistics.median(res["times"]) * 1000)
cases = []
for key in rows:
    for s in sides:
        if key.startswith(s + "_"):
            case = key[len(s) + 1:]
            if case not in cases:
                cases.append(case)
print("| case | " + " | ".join(f"{s} (ms, median of rounds; min-max)" for s in sides) + " |")
print("|---|" + "---|" * len(sides))
for case in sorted(cases):
    cells = []
    for s in sides:
        v = rows.get(f"{s}_{case}")
        cells.append("-" if not v else f"{statistics.median(v):.1f} ({min(v):.1f}-{max(v):.1f})")
    print(f"| `{case.replace('_', ' ').strip()}` | " + " | ".join(cells) + " |")
if "base" in sides and "head" in sides:
    print()
    print("| case | head vs base |")
    print("|---|---|")
    for case in sorted(cases):
        b, h = rows.get(f"base_{case}"), rows.get(f"head_{case}")
        if b and h:
            bm, hm = statistics.median(b), statistics.median(h)
            print(f"| `{case.replace('_', ' ').strip()}` | {hm:.1f} / {bm:.1f} ms = {100 * (hm - bm) / bm:+.1f}% |")
