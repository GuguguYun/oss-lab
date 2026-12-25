#!/bin/bash
# Same-runner A/B of mcp-server-kubernetes builds over its two network transports.
# usage (cwd = directory with the probe clients): http-ab.sh ROUNDS SIDE...
# SIDE is a directory under $GITHUB_WORKSPACE holding a built checkout (dist/index.js).
# For every side x transport x client a fresh server is started against the kind cluster;
# afterwards we record whether the server process is still running and how often its log says
# "Already connected" (the SDK refusing a second transport) or reports a failed request.
R=$1; shift
port=3100
S="$GITHUB_STEP_SUMMARY"
{
  echo
  echo "| build | transport | client: scenario | requests ok | requests failed | failed by method | sample error | server still running afterwards | server log: \"Already connected\" / \"Error handling MCP request\" |"
  echo "|---|---|---|---|---|---|---|---|---|"
} >> "$S"
for side in "$@"; do
  for mode in http sse; do
    for c in ts:burst ts:two ts:join py:burst go:burst; do
      port=$((port + 1))
      if [ $mode = http ]; then var=ENABLE_UNSAFE_STREAMABLE_HTTP_TRANSPORT; path=/mcp; else var=ENABLE_UNSAFE_SSE_TRANSPORT; path=/sse; fi
      log=/tmp/srv-$side-$mode-${c/:/-}.log
      env $var=1 PORT=$port HOST=127.0.0.1 node "$GITHUB_WORKSPACE/$side/dist/index.js" > "$log" 2>&1 &
      spid=$!
      for i in $(seq 1 60); do curl -sf http://127.0.0.1:$port/health >/dev/null && break; sleep 0.5; done
      url=http://127.0.0.1:$port$path
      case $c in
        ts:*) res=$(timeout 300 node ts-probe.mjs ${c#ts:} $url $R 2>/dev/null | tail -1) ;;
        py:*) res=$(timeout 300 /tmp/pyc/bin/python py_probe.py $url $R 2>/dev/null | tail -1) ;;
        go:*) res=$(timeout 300 go-probe/client $url $R 2>/dev/null | tail -1) ;;
      esac
      sleep 1
      if kill -0 $spid 2>/dev/null; then alive=yes; kill $spid; wait $spid 2>/dev/null; else wait $spid; alive="**no** (exit $?)"; fi
      ac=$(grep -c 'Already connected' "$log"); eh=$(grep -c 'Error handling MCP request' "$log")
      echo "$side $mode $c -> $res | alive=$alive"
      [ -z "$res" ] && res='{"ok":"-","failed":"-","samples":["no output"]}'
      okn=$(echo "$res" | jq -r '.ok'); fl=$(echo "$res" | jq -r '.failed')
      by=$(echo "$res" | jq -r 'if (.steps // []) | length > 0 then (.steps | join(" ")) else ((.failedBy // {}) | to_entries | map("\(.key) \(.value)") | join(", ")) end')
      smp=$(echo "$res" | jq -r '(.samples // [])[0] // ""' | tr '|' '/' | cut -c1-110)
      echo "| $side | $mode | $c | $okn | $fl | $by | $smp | $alive | $ac / $eh |" >> "$S"
    done
  done
done
