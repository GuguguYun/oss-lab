#!/bin/bash
# openlit.init() cold time, base vs head venvs alternating. usage: initab.sh <venv dir prefix> <pricing.json> <out dir> <env label>
set -u
V=$1; PRICING=$2; OUT=$(mkdir -p "$3" && cd "$3" && pwd); ENVL=$4
HERE=$(cd "$(dirname "$0")" && pwd)
R=$OUT/initab.ndjson
for r in 1 2 3; do
  for i in 1 2 3 4 5; do
    for side in base head; do
      "$V-$side/bin/python" "$HERE/initab.py" "$ENVL/$side" "$PRICING" >> "$R"
    done
  done
done
for side in base head; do
  "$V-$side/bin/python" "$HERE/initab.py" "$ENVL/$side" "$PRICING" "$OUT/init-profile-$ENVL-$side.txt" > /dev/null
done
python3 - "$R" "$ENVL" <<'EOF' | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
import json, statistics as st, sys
rows = [json.loads(l) for l in open(sys.argv[1]) if l.startswith("{")]
envl = sys.argv[2]
print(f"\n### openlit.init() cold, env `{envl}` (15 runs per side, alternating)\n")
print("| side | init median s | min | max | openlit.instrumentation modules imported | wrapped |")
print("|---|---|---|---|---|---|")
for side in ("base", "head"):
    v = [r for r in rows if r["label"] == f"{envl}/{side}"]
    xs = [r["init_s"] for r in v]
    print(f"| {side} | {st.median(xs):.3f} | {min(xs):.3f} | {max(xs):.3f} | {v[-1]['instr_modules']} ({v[-1]['instr_packages']} packages) | {'; '.join(v[-1]['wrapped'])} |")
EOF
