#!/bin/bash
# openlit python SDK: import time, init time (pricing fetch), per-call overhead on OpenAI client calls.
# usage: perf.sh <bin dir with fakellm> <openlit checkout> <out dir>; python env with openlit + openai active
set -u
BIN=$(cd "$1" && pwd); SRC=$(cd "$2" && pwd); OUT=$(mkdir -p "$3" && cd "$3" && pwd)
HERE=$(cd "$(dirname "$0")" && pwd)
ROUNDS=${ROUNDS:-3}
R=$OUT/res.ndjson; : > "$R"
"$BIN/fakellm" -addr :9100 > "$OUT/fakellm.log" 2>&1 &
for _ in $(seq 1 100); do curl -fsS -o /dev/null http://127.0.0.1:9100/health && break; sleep 0.05; done
PRICING=$SRC/assets/pricing.json
python -c "import openlit, openai, sys; print('openlit', openlit.__file__, 'openai', openai.__version__, sys.version)" | tee -a "$OUT/versions.txt"

# 1) import time, cold processes
for i in $(seq 1 10); do
  for m in openai openlit; do
    python -c "import time;t=time.perf_counter();import $m;print('{\"import\":\"$m\",\"s\":%f}'%(time.perf_counter()-t))" >> "$R"
  done
done
python -X importtime -c "import openlit" 2> "$OUT/importtime-openlit.txt"
sort -t'|' -k2 -n -r "$OUT/importtime-openlit.txt" | head -40 > "$OUT/importtime-top.txt"

# 2) init time: default (fetches pricing.json from GitHub on every init) vs local pricing file
for r in $(seq 1 "$ROUNDS"); do
  for i in 1 2 3; do
    python "$HERE/bench.py" init default >> "$R"
    python "$HERE/bench.py" init local "$PRICING" >> "$R"
  done
done
# GitHub raw unreachable (packets dropped, as behind a strict firewall): send the name to a blackhole address
echo "10.255.255.1 raw.githubusercontent.com" | sudo tee -a /etc/hosts > /dev/null
for i in 1 2; do python "$HERE/bench.py" init default | sed 's/"pricing": "default"/"pricing": "default_blackholed"/' >> "$R"; done
python "$HERE/bench.py" init local "$PRICING" | sed 's/"pricing": "local"/"pricing": "local_blackholed"/' >> "$R"
sudo sed -i '/raw.githubusercontent.com/d' /etc/hosts

# 3) per-call overhead (openlit with a local pricing file so the fetch does not count)
for r in $(seq 1 "$ROUNDS"); do
  for m in none openlit; do
    python "$HERE/bench.py" calls $m 1000 0 16 "$PRICING" | sed "s/^{/{\"round\": $r, \"scen\": \"ns16\", /" >> "$R"
    python "$HERE/bench.py" calls $m 500 1 16 "$PRICING" | sed "s/^{/{\"round\": $r, \"scen\": \"st16\", /" >> "$R"
    python "$HERE/bench.py" calls $m 100 1 1000 "$PRICING" | sed "s/^{/{\"round\": $r, \"scen\": \"st1000\", /" >> "$R"
    python "$HERE/bench.py" calls $m 20 1 8000 "$PRICING" | sed "s/^{/{\"round\": $r, \"scen\": \"st8000\", /" >> "$R"
  done
done
python "$HERE/summary.py" "$OUT" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
