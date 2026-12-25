"""
Summarize txtai A/B runs: median over rounds of each per-round p50 (and of index times), plus output digests.

usage: python ab_summary.py <dir> <side> [<side> ...]
"""

import glob
import json
import statistics
import sys


def main():
    path, sides = sys.argv[1], sys.argv[2:]
    data = {s: [json.load(open(f)) for f in sorted(glob.glob(f"{path}/{s}-r*.json"))] for s in sides}
    keys = list(next(iter(data.values()))[0]["results"].keys())
    metrics = list(next(iter(data.values()))[0]["results"][keys[0]].keys())

    print("| config | metric | " + " | ".join(sides) + " |")
    print("|---|---|" + "---|" * len(sides))
    for key in keys:
        for m in metrics:
            cells = []
            for s in sides:
                vals = []
                for run in data[s]:
                    v = run["results"][key][m]
                    vals.append(v["p50"] if isinstance(v, dict) else v)
                med = statistics.median(vals)
                spread = (max(vals) - min(vals)) / med * 100 if med else 0
                unit = "s" if m.endswith("_s") else "ms"
                cells.append(f"{med:.3f} {unit} (±{spread:.0f}%)" if unit == "s" else f"{med:.2f} {unit} (±{spread:.0f}%)")
            print(f"| {key} | {m} | " + " | ".join(cells) + " |")

    print("\nOutput digests (search results before and after the write sequence, final count) per side and round:\n")
    print("| config | " + " | ".join(sides) + " |")
    print("|---|" + "---|" * len(sides))
    for key in keys:
        cells = []
        for s in sides:
            ds = sorted({run["outputs"][key]["digest"] + "/" + str(run["outputs"][key]["count"]) for run in data[s]})
            cells.append(", ".join(ds))
        print(f"| {key} | " + " | ".join(cells) + " |")

    print("\nImported txtai per side: " + "; ".join(f"{s}: {data[s][0]['txtai']}" for s in sides))


if __name__ == "__main__":
    main()
