#!/bin/bash
# llama-swap overhead and model-swap latency, against a fake OpenAI server (no model, no key).
# usage: perf.sh <bin dir with fakellm loadgen ls-*> <out dir>
#   sides: every ls-<name> binary in the bin dir, plus "direct" (client -> fakellm, no proxy)
#   env: ROUNDS (3), SWAP_LOADS ("0ms 300ms 1500ms 4000ms"), SWAPS (8), SKIP_LOAD (unset)
set -u
BIN=$(cd "$1" && pwd); OUT=$(mkdir -p "$2" && cd "$2" && pwd)
ROUNDS=${ROUNDS:-3}
RES=$OUT/load.ndjson; SW=$OUT/swap.ndjson; : > "$RES"; : > "$SW"
SIDES=(direct); for b in "$BIN"/ls-*; do SIDES+=("$(basename "$b")"); done
echo "sides: ${SIDES[*]}"

mkcfg() { # $1 file, $2 extra top-level yaml, $3 fakellm extra args
  cat > "$1" <<EOF
logLevel: warn
healthCheckTimeout: 120
$2
models:
  m:
    cmd: "$BIN/fakellm -addr :\${PORT} $3"
    proxy: "http://127.0.0.1:\${PORT}"
    checkEndpoint: /health
    concurrencyLimit: 1000
EOF
}
mkcfg "$OUT/cfg-default.yaml" "" ""
mkcfg "$OUT/cfg-nocap.yaml" "captureBuffer: 0" ""
mkcfg "$OUT/cfg-file.yaml" "store:
  path: $OUT/activity.sqlite" ""

wait_http() { for _ in $(seq 1 200); do curl -fsS -o /dev/null "$1" 2>/dev/null && return 0; sleep 0.05; done; echo "timeout waiting $1"; return 1; }

python3 - > "$OUT/big.json" <<'EOF'
import json
print(json.dumps({"model":"m","max_tokens":16,"messages":[{"role":"system","content":"x"*20000},{"role":"user","content":"lorem ipsum "*8000}]}))
EOF
SMALL='{"model":"m","max_tokens":16,"messages":[{"role":"user","content":"hello"}]}'
SMALL_ST='{"model":"m","max_tokens":16,"stream":true,"messages":[{"role":"user","content":"hello"}]}'
LONG_ST='{"model":"m","max_tokens":1000,"stream":true,"messages":[{"role":"user","content":"hello"}]}'
LONG_NS='{"model":"m","max_tokens":1000,"messages":[{"role":"user","content":"hello"}]}'

scen() { # $1 side label, $2 url, $3 variant
  local u=$2 L="$1/$3"
  "$BIN/loadgen" -url "$u" -body "$SMALL" -c 1 -n 600 -warmup 50 -label "$L|ns16_c1" >> "$RES"
  "$BIN/loadgen" -url "$u" -body "$SMALL_ST" -stream -c 1 -n 400 -warmup 30 -label "$L|st16_c1" >> "$RES"
  "$BIN/loadgen" -url "$u" -body "$LONG_ST" -stream -c 1 -n 80 -warmup 5 -label "$L|st1000_c1" >> "$RES"
  "$BIN/loadgen" -url "$u" -body "$LONG_NS" -c 1 -n 150 -warmup 10 -label "$L|ns1000_c1" >> "$RES"
  "$BIN/loadgen" -url "$u" -body "@$OUT/big.json" -c 1 -n 200 -warmup 20 -label "$L|bigreq_c1" >> "$RES"
  "$BIN/loadgen" -url "$u" -body "$SMALL" -c 8 -n 4000 -warmup 200 -label "$L|ns16_c8" >> "$RES"
  "$BIN/loadgen" -url "$u" -body "$SMALL_ST" -stream -c 64 -n 6000 -warmup 300 -label "$L|st16_c64" >> "$RES"
}

if [ -z "${SKIP_LOAD:-}" ]; then
for r in $(seq 1 "$ROUNDS"); do
  # rotate side order every round so drift hits each side alike
  n=${#SIDES[@]}; order=()
  for i in $(seq 0 $((n-1))); do order+=("${SIDES[$(( (i + r) % n ))]}"); done
  for s in "${order[@]}"; do
    if [ "$s" = direct ]; then
      "$BIN/fakellm" -addr :9100 & fp=$!
      wait_http http://127.0.0.1:9100/health
      scen "r$r/direct" http://127.0.0.1:9100/v1/chat/completions plain
      kill $fp; wait $fp 2>/dev/null
      continue
    fi
    for v in default nocap file; do
      rm -f "$OUT"/activity*.sqlite*
      "$BIN/$s" -config "$OUT/cfg-$v.yaml" -listen 127.0.0.1:8080 > "$OUT/$s-$v-r$r.log" 2>&1 & lp=$!
      wait_http http://127.0.0.1:8080/health
      curl -fsS -o /dev/null http://127.0.0.1:8080/v1/chat/completions -H 'Content-Type: application/json' -d "$SMALL"
      scen "r$r/$s" http://127.0.0.1:8080/v1/chat/completions "$v"
      echo "{\"label\":\"r$r/$s/$v|rss_kb\",\"rss_kb\":$(ps -o rss= -p $lp | tr -d ' ')}" >> "$RES"
      kill $lp; wait $lp 2>/dev/null
      pkill -f "$BIN/fakellm" 2>/dev/null; sleep 0.3
    done
  done
done
fi

# Model swap latency: two models, each a fakellm that answers 503 "Loading model" for LOAD after it starts
# listening (like llama-server). Requests alternate a, b, a, b ... so every request is a swap.
for r in $(seq 1 "$ROUNDS"); do
  for load in ${SWAP_LOADS:-0ms 300ms 1500ms 4000ms}; do
    cat > "$OUT/cfg-swap.yaml" <<EOF
logLevel: warn
healthCheckTimeout: 120
models:
  a:
    cmd: "$BIN/fakellm -addr :\${PORT} -load $load"
    proxy: "http://127.0.0.1:\${PORT}"
  b:
    cmd: "$BIN/fakellm -addr :\${PORT} -load $load"
    proxy: "http://127.0.0.1:\${PORT}"
EOF
    for b in "$BIN"/ls-*; do
      s=$(basename "$b")
      "$b" -config "$OUT/cfg-swap.yaml" -listen 127.0.0.1:8080 > "$OUT/$s-swap-r$r-$load.log" 2>&1 & lp=$!
      wait_http http://127.0.0.1:8080/health
      for i in $(seq 1 "${SWAPS:-8}"); do
        for m in a b; do
          t=$(curl -sS -o /dev/null -w '%{time_total}' http://127.0.0.1:8080/v1/chat/completions -H 'Content-Type: application/json' \
              -d "{\"model\":\"$m\",\"max_tokens\":4,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}")
          echo "{\"side\":\"$s\",\"round\":$r,\"load\":\"$load\",\"i\":$i,\"model\":\"$m\",\"secs\":$t}" >> "$SW"
        done
      done
      kill $lp; wait $lp 2>/dev/null; pkill -f "$BIN/fakellm" 2>/dev/null; sleep 0.3
    done
  done
done
python3 "$(dirname "$0")/summary.py" "$OUT" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
