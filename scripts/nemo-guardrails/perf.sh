#!/bin/bash
# NeMo Guardrails: import / init time and per-request framework overhead against fakellm, for the
# LLMRails engine and the Guardrails (IORails) engine, optionally base vs head side by side.
# usage: perf.sh <bin dir with fakellm> <out dir> <venv prefix>   (venvs <prefix>-base [<prefix>-head])
set -u
BIN=$(cd "$1" && pwd); OUT=$(mkdir -p "$2" && cd "$2" && pwd); VP=$3
HERE=$(cd "$(dirname "$0")" && pwd)
ROUNDS=${ROUNDS:-3}
R=$OUT/res.ndjson; : > "$R"
SIDES=(); for s in base head; do [ -x "$VP-$s/bin/python" ] && SIDES+=($s); done
# self check prompts ask "Should ... be blocked (Yes or No)?": answer No so the request goes on to the main model
"$BIN/fakellm" -addr :9100 -rule 'be blocked (Yes or No)=>No' > "$OUT/fakellm.log" 2>&1 &
for _ in $(seq 1 100); do curl -fsS -o /dev/null http://127.0.0.1:9100/health && break; sleep 0.05; done
stats() { curl -fsS http://127.0.0.1:9100/_stats; curl -fsS -o /dev/null -X POST http://127.0.0.1:9100/_reset; }
py() { "$VP-$1/bin/python" "$HERE/bench.py" "${@:2}"; }
tag() { sed "s/^{/{\"side\": \"$1\", \"round\": $2, /"; }

for s in "${SIDES[@]}"; do
  for i in $(seq 1 5); do py $s import | tag $s 0 >> "$R"; done
  for e in llmrails guardrails; do for c in plain selfcheck-io; do
    py $s init $e "$HERE/cfg-$c" | tag $s 0 >> "$R"
  done; done
done
"$VP-base/bin/python" -X importtime -c "from nemoguardrails import LLMRails, RailsConfig" 2> "$OUT/importtime.txt"
sort -t'|' -k2 -n -r "$OUT/importtime.txt" | head -40 > "$OUT/importtime-top.txt"

# upstream calls per guarded request (20 warm-up + 10 measured = 30 requests)
stats > /dev/null
for e in llmrails guardrails; do for c in plain selfcheck-io; do
  py base gen $e "$HERE/cfg-$c" 10 1 > "$OUT/calls-$e-$c.json"
  echo "{\"calls\":\"$e/$c\",\"stats\":$(stats),\"requests\":30,\"reply\":$(python3 -c "import json,sys;print(json.dumps(json.load(open(sys.argv[1]))['reply']))" "$OUT/calls-$e-$c.json")}" >> "$R"
done; done

for r in $(seq 1 "$ROUNDS"); do
  py base direct 300 1 | tag direct $r >> "$R"
  py base direct 1000 32 | tag direct $r >> "$R"
  for e in guardrails llmrails; do for c in plain selfcheck-io; do
    for s in "${SIDES[@]}"; do
      py $s gen $e "$HERE/cfg-$c" 300 1 | tag $s $r >> "$R"
      py $s gen $e "$HERE/cfg-$c" 1000 32 | tag $s $r >> "$R"
    done
  done; done
done
for s in "${SIDES[@]}"; do
  py $s gen guardrails "$HERE/cfg-selfcheck-io" 300 1 "$OUT/profile-$s-guardrails-selfcheck-io.txt" > /dev/null
  py $s gen llmrails "$HERE/cfg-plain" 300 1 "$OUT/profile-$s-llmrails-plain.txt" > /dev/null
done
python3 "$HERE/summary.py" "$OUT" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
