#!/bin/bash
# usage: run_loop.sh LABEL REPS -- COMMAND...   (COMMAND gets $PORT exported)
# Starts fake_openai.py on a fresh port for every repetition, runs COMMAND,
# keeps the request log per repetition and prints gaps.py's summary.
set -u
label=$1; reps=$2; shift 3
here=$(cd "$(dirname "$0")" && pwd)
logs=()
for i in $(seq 1 "$reps"); do
  export PORT=$((18000 + RANDOM % 2000)); export OPENAI_BASE_URL=http://127.0.0.1:$PORT/v1 OPENAI_API_BASE=http://127.0.0.1:$PORT/v1
  log=/tmp/req-$label-$i.jsonl; rm -f "$log"
  python3 "$here/fake_openai.py" "$PORT" "$log" & srv=$!
  for _ in $(seq 50); do curl -s -o /dev/null "http://127.0.0.1:$PORT/v1/models" && break; sleep 0.1; done
  t0=$(date +%s.%N); "$@" 2>&1 | tail -n 3; echo "rep $i: $(echo "$(date +%s.%N) - $t0" | bc) s wall"
  kill $srv; wait $srv 2>/dev/null
  logs+=("$log")
done
python3 "$here/gaps.py" "$label" "${logs[@]}"
