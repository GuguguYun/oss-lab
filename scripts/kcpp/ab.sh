#!/bin/bash
# Run the client-SDK probes against several KoboldCpp builds on the same runner.
# usage: ab.sh <model.gguf> <modes> <side>=<launcher> ...
#   modes: comma list of "default" (built-in instruct adapter) and/or "jinja" (--jinja)
#   launcher: a release binary path, or "src:<dir>" for a source checkout built with make
# env: ONLY (comma list of python checks), NODE_PROBES=1 (run the Node probes even with ONLY), EXTRA_ARGS (extra server flags)
set -u
MODEL=$1; MODES=$2; shift 2
HERE=$(cd "$(dirname "$0")" && pwd)
PORT=5001
mkdir -p /tmp/kcpp-res
for spec in "$@"; do
  side=${spec%%=*}; launcher=${spec#*=}
  for mode in ${MODES//,/ }; do
    flags=(--model "$MODEL" --port $PORT --contextsize 4096 --skiplauncher --usecpu --threads 4 ${EXTRA_ARGS:-})
    [ "$mode" = jinja ] && flags+=(--jinja)
    log=/tmp/kcpp-res/srv-$side-$mode.log
    if [[ $launcher == src:* ]]; then
      dir=${launcher#src:}
      (cd "$dir" && exec python3 koboldcpp.py "${flags[@]}") >"$log" 2>&1 &
    else
      "$launcher" "${flags[@]}" >"$log" 2>&1 &
    fi
    pid=$!
    for i in $(seq 1 180); do
      curl -sf "http://127.0.0.1:$PORT/api/extra/version" >/dev/null 2>&1 && break
      kill -0 $pid 2>/dev/null || break
      sleep 1
    done
    echo "=== $side/$mode: $(curl -s http://127.0.0.1:$PORT/api/extra/version)"
    timeout 1500 /tmp/pyc/bin/python "$HERE/probe_py.py" "http://127.0.0.1:$PORT" "/tmp/kcpp-res/py-$side-$mode.jsonl" "${ONLY:-}" || echo "python probe exit $?"
    if [ -z "${ONLY:-}" ] || [ "${NODE_PROBES:-0}" = 1 ]; then
      (cd /tmp/nodeprobe && timeout 900 node probe_node.mjs "http://127.0.0.1:$PORT" "/tmp/kcpp-res/node-$side-$mode.jsonl") || echo "node probe exit $?"
      (cd /tmp/nodeprobe && timeout 600 node probe_aisdk.mjs "http://127.0.0.1:$PORT" "/tmp/kcpp-res/aisdk-$side-$mode.jsonl") || echo "ai sdk probe exit $?"
    fi
    kill $pid 2>/dev/null; sleep 2; kill -9 $pid 2>/dev/null; pkill -9 -f "koboldcpp" 2>/dev/null; sleep 1
  done
done
/tmp/pyc/bin/python "$HERE/summary.py" /tmp/kcpp-res "$@"
