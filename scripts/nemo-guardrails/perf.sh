#!/bin/bash
# NeMo Guardrails: import / init time and per-request framework overhead against fakellm.
# usage: perf.sh <bin dir with fakellm> <out dir>   (python env with nemoguardrails active)
set -u
BIN=$(cd "$1" && pwd); OUT=$(mkdir -p "$2" && cd "$2" && pwd)
HERE=$(cd "$(dirname "$0")" && pwd)
ROUNDS=${ROUNDS:-3}
R=$OUT/res.ndjson; : > "$R"
"$BIN/fakellm" -addr :9100 > "$OUT/fakellm.log" 2>&1 &
for _ in $(seq 1 100); do curl -fsS -o /dev/null http://127.0.0.1:9100/health && break; sleep 0.05; done
stats() { curl -fsS http://127.0.0.1:9100/_stats; curl -fsS -o /dev/null -X POST http://127.0.0.1:9100/_reset; }

for i in $(seq 1 5); do python "$HERE/bench.py" import >> "$R"; done
python -X importtime -c "from nemoguardrails import LLMRails, RailsConfig" 2> "$OUT/importtime.txt"
sort -t'|' -k2 -n -r "$OUT/importtime.txt" | head -40 > "$OUT/importtime-top.txt"
for c in plain selfcheck selfcheck-io; do
  for i in 1 2 3; do python "$HERE/bench.py" init "$HERE/cfg-$c" >> "$R"; done
done

# upstream calls per guarded request
stats > /dev/null
for c in plain selfcheck selfcheck-io; do
  python "$HERE/bench.py" gen "$HERE/cfg-$c" 10 1 > /dev/null
  echo "{\"calls_cfg\":\"$c\",\"stats\":$(stats),\"requests\":30}" >> "$R"
done

for r in $(seq 1 "$ROUNDS"); do
  python "$HERE/bench.py" direct 300 1 | sed "s/^{/{\"round\": $r, /" >> "$R"
  for c in plain selfcheck selfcheck-io; do
    python "$HERE/bench.py" gen "$HERE/cfg-$c" 300 1 | sed "s/^{/{\"round\": $r, /" >> "$R"
  done
  python "$HERE/bench.py" direct 1000 32 | sed "s/^{/{\"round\": $r, /" >> "$R"
  python "$HERE/bench.py" gen "$HERE/cfg-plain" 1000 32 | sed "s/^{/{\"round\": $r, /" >> "$R"
  python "$HERE/bench.py" gen "$HERE/cfg-selfcheck-io" 600 32 | sed "s/^{/{\"round\": $r, /" >> "$R"
done
python "$HERE/bench.py" gen "$HERE/cfg-plain" 300 1 "$OUT/profile-plain.txt" > /dev/null
python "$HERE/bench.py" gen "$HERE/cfg-selfcheck-io" 300 1 "$OUT/profile-selfcheck-io.txt" > /dev/null
python "$HERE/summary.py" "$OUT" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
