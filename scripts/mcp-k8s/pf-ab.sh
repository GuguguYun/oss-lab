#!/bin/bash
# After a real stdio client starts a port_forward and quits its own way, does the
# `kubectl port-forward` child outlive mcp-server-kubernetes? usage (cwd = clients dir): pf-ab.sh ROUNDS SIDE...
R=$1; shift
S="$GITHUB_STEP_SUMMARY"
{
  echo
  echo "| build | client | runs | client result (last run) | server processes left 5 s after the client returned | \`kubectl port-forward\` processes left | local port still listening | next session's port_forward on the same port | a connection to the port afterwards |"
  echo "|---|---|---|---|---|---|---|---|---|"
} >> "$S"
port=18000
for side in "$@"; do
  srv="$GITHUB_WORKSPACE/$side/dist/index.js"
  for c in ts py go; do
    left_srv=0; left_pf=0; listen=0; next_ok=0; conn_ok=0; next_err=""
    for r in $(seq 1 $R); do
      port=$((port + 1))
      case $c in
        ts) res=$(timeout 120 node ts-pf.mjs $port node "$srv" 2>&1 | tail -1) ;;
        py) res=$(timeout 120 /tmp/pyc/bin/python py_pf.py $port node "$srv" 2>&1 | tail -1) ;;
        go) res=$(timeout 120 go-pf/client $port node "$srv" 2>&1 | tail -1) ;;
      esac
      sleep 5
      ns=$(pgrep -f -c "node $srv" || true); np=$(pgrep -f -c "kubectl port-forward .*$port:80" || true)
      left_srv=$((left_srv + ns)); left_pf=$((left_pf + np))
      nl=$(ss -Hltn "sport = :$port" | wc -l); [ "$nl" -gt 0 ] && listen=$((listen + 1))
      # a new session asks for the same local port (before anything connects to it)
      nxt=$(timeout 120 node ts-pf.mjs $port node "$srv" 2>&1 | tail -1)
      case "$nxt" in "port_forward ok"*) next_ok=$((next_ok + 1)) ;; *) next_err="$nxt" ;; esac
      sleep 5
      # whatever still holds the port now: does a connection get through to nginx?
      code=$(curl -s -m 3 -o /dev/null -w '%{http_code}' http://127.0.0.1:$port/ || true)
      [ "$code" = 200 ] && conn_ok=$((conn_ok + 1))
      echo "$side $c run $r: $res | after: server procs $ns, port-forward procs $np, listening sockets $nl | next: $nxt | curl afterwards: $code"
      pkill -f "kubectl port-forward .*$port:80" || true; pkill -f "node $srv" || true; sleep 1
    done
    echo "| $side | $c | $R | $(echo "$res" | tr '|' '/' | cut -c1-140) | $left_srv | $left_pf | $listen of $R | $next_ok of $R succeeded$( [ -n "$next_err" ] && echo ": $(echo "$next_err" | tr '|' '/' | cut -c1-120)") | $conn_ok of $R got HTTP 200 |" >> "$S"
  done
done
