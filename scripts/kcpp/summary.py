#!/usr/bin/env python3
"""Turn /tmp/kcpp-res/{py,node}-<side>-<mode>.jsonl into a markdown table (stdout + job summary)."""
import glob
import json
import os
import sys

d = sys.argv[1]
sides = [s.split("=", 1)[0] for s in sys.argv[2:]]
cols, table, details = [], {}, []
for f in sorted(glob.glob(os.path.join(d, "*.jsonl"))):
    base = os.path.basename(f)[:-6]
    kind, rest = base.split("-", 1)
    side, mode = rest.rsplit("-", 1)
    col = f"{side}/{mode}"
    if col not in cols:
        cols.append(col)
    for line in open(f):
        if not line.strip():
            continue
        r = json.loads(line)
        table.setdefault(r["check"], {})[col] = r
cols.sort(key=lambda c: (c.split("/")[1], sides.index(c.split("/")[0]) if c.split("/")[0] in sides else 99))
out = ["| check | " + " | ".join(cols) + " |", "|---|" + "---|" * len(cols)]
for check, row in table.items():
    cells = []
    for c in cols:
        r = row.get(c)
        cells.append("" if r is None else ("ok" if r["ok"] else "**FAIL**"))
    out.append(f"| {check} | " + " | ".join(cells) + " |")
    vals = {c: row[c]["detail"] for c in cols if c in row and not row[c]["ok"]}
    if vals:
        details.append(f"\n**{check}**")
        for c, v in vals.items():
            details.append(f"- {c}: `{v[:400]}`")
    # always show timing details for disconnect checks
    if check.startswith(("abort", "node_abort")):
        for c in cols:
            if c in row and row[c]["ok"]:
                details.append(f"- {check} {c}: `{row[c]['detail'][:200]}`")
text = "\n".join(out) + "\n\nFailures:\n" + "\n".join(details) + "\n"
print(text)
p = os.environ.get("GITHUB_STEP_SUMMARY")
if p:
    with open(p, "a") as f:
        f.write(text)
