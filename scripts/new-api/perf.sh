#!/bin/bash
# new-api relay overhead against a fake OpenAI upstream (no real key), and SQL statements per relay request.
# usage: perf.sh <bin dir with fakellm loadgen na-*> <out dir>
#   env: ROUNDS (3), VARIANTS ("default memcache redis"), SCEN ("full" | "quick")
set -u
BIN=$(cd "$1" && pwd); OUT=$(mkdir -p "$2" && cd "$2" && pwd)
ROUNDS=${ROUNDS:-3}; VARIANTS=${VARIANTS:-default memcache redis}
RES=$OUT/load.ndjson; : > "$RES"
SIDES=(); for b in "$BIN"/na-*; do SIDES+=("$(basename "$b")"); done
PW=Bench-pass-1234
J='Content-Type: application/json'

wait_http() { for _ in $(seq 1 400); do curl -fsS -o /dev/null "$1" 2>/dev/null && return 0; sleep 0.05; done; echo "timeout waiting $1"; return 1; }

"$BIN/fakellm" -addr :9100 > "$OUT/fakellm.log" 2>&1 &
wait_http http://127.0.0.1:9100/health

# start new-api: $1 binary, $2 variant, $3 log file, extra env in $EXTRA
start_na() {
  local d=$OUT/data-$$-$RANDOM; rm -rf "$d"; mkdir -p "$d"
  local envs=(PORT=3000 SQLITE_PATH="$d/one-api.db" SESSION_SECRET=bench-secret-0123456789 CRYPTO_SECRET=bench-crypto-0123456789 TZ=UTC GIN_MODE=release)
  case $2 in
    memcache) envs+=(MEMORY_CACHE_ENABLED=true) ;;
    redis) envs+=(REDIS_CONN_STRING=redis://127.0.0.1:6379/0 MEMORY_CACHE_ENABLED=true) ;;
    batch) envs+=(BATCH_UPDATE_ENABLED=true) ;;
    redisbatch) envs+=(REDIS_CONN_STRING=redis://127.0.0.1:6379/0 MEMORY_CACHE_ENABLED=true BATCH_UPDATE_ENABLED=true) ;;
  esac
  [ "$2" = redis ] || [ "$2" = redisbatch ] && redis-cli flushall > /dev/null
  (cd "$d" && exec env "${envs[@]}" ${EXTRA:-} "$1" --log-dir "$d/logs") > "$3" 2>&1 &
  NA_PID=$!
  wait_http http://127.0.0.1:3000/api/status || { tail -50 "$3"; return 1; }
}

# setup root, channel to fakellm, unlimited token; sets KEY
setup_na() {
  curl -sS http://127.0.0.1:3000/api/setup -H "$J" -d "{\"username\":\"root\",\"password\":\"$PW\",\"confirmPassword\":\"$PW\",\"SelfUseModeEnabled\":true,\"DemoSiteEnabled\":false}" > "$OUT/setup.json"
  local login; login=$(curl -sS http://127.0.0.1:3000/api/user/login -H "$J" -d "{\"username\":\"root\",\"password\":\"$PW\"}")
  local at uid; at=$(jq -r '.data.access_token // empty' <<< "$login"); uid=$(jq -r '.data.user.id // .data.id // empty' <<< "$login")
  [ -n "$at" ] || { echo "login failed: $login" | head -c 600; return 1; }
  local A=(-H "Authorization: Bearer $at" -H "New-Api-User: $uid" -H "$J")
  curl -sS http://127.0.0.1:3000/api/channel/ "${A[@]}" -d '{"mode":"single","channel":{"type":1,"name":"fake","key":"sk-fake-upstream","base_url":"http://127.0.0.1:9100","models":"gpt-4o-mini","group":"default","status":1}}' > "$OUT/channel.json"
  curl -sS http://127.0.0.1:3000/api/token/ "${A[@]}" -d '{"name":"bench","remain_quota":0,"unlimited_quota":true,"expired_time":-1,"model_limits_enabled":false,"group":""}' > "$OUT/token.json"
  local tl tid; tl=$(curl -sS 'http://127.0.0.1:3000/api/token/?p=1&page_size=10' "${A[@]}"); tid=$(jq -r '(.data.items // .data)[0].id // empty' <<< "$tl")
  [ -n "$tid" ] || { echo "token list failed: $tl $(cat "$OUT/token.json") $(cat "$OUT/channel.json")" | head -c 1200; return 1; }
  KEY=$(curl -sS -X POST "http://127.0.0.1:3000/api/token/$tid/key" "${A[@]}" | jq -r '.data.key // empty')
  case $KEY in sk-*) ;; *) KEY="sk-$KEY" ;; esac
  # channel abilities are synced by a background system task: wait until the relay finds the channel
  local probe t0=$SECONDS
  for _ in $(seq 1 120); do
    probe=$(curl -sS http://127.0.0.1:3000/v1/chat/completions -H "$J" -H "Authorization: Bearer $KEY" -d "$SMALL")
    jq -e '.choices[0].message.content' <<< "$probe" > /dev/null 2>&1 && break
    sleep 0.5
  done
  jq -e '.choices[0].message.content' <<< "$probe" > /dev/null || { echo "probe failed: $probe $(cat "$OUT/channel.json")" | head -c 1200; return 1; }
  echo "setup ok, relay ready after $((SECONDS - t0)) s"
}

SMALL='{"model":"gpt-4o-mini","max_tokens":16,"messages":[{"role":"user","content":"hello"}]}'
SMALL_ST='{"model":"gpt-4o-mini","max_tokens":16,"stream":true,"messages":[{"role":"user","content":"hello"}]}'
LONG_ST='{"model":"gpt-4o-mini","max_tokens":1000,"stream":true,"messages":[{"role":"user","content":"hello"}]}'
python3 - > "$OUT/big.json" <<'EOF'
import json
print(json.dumps({"model":"gpt-4o-mini","max_tokens":16,"messages":[{"role":"system","content":"x"*20000},{"role":"user","content":"lorem ipsum "*8000}]}))
EOF

scen() { # $1 label prefix, $2 base url, $3 auth header
  local u=$2/v1/chat/completions L=$1
  "$BIN/loadgen" -url "$u" -H "$3" -body "$SMALL" -c 1 -n 600 -warmup 50 -label "$L|ns16_c1" >> "$RES"
  "$BIN/loadgen" -url "$u" -H "$3" -body "$SMALL_ST" -stream -c 1 -n 400 -warmup 30 -label "$L|st16_c1" >> "$RES"
  "$BIN/loadgen" -url "$u" -H "$3" -body "$LONG_ST" -stream -c 1 -n 60 -warmup 5 -label "$L|st1000_c1" >> "$RES"
  "$BIN/loadgen" -url "$u" -H "$3" -body "@$OUT/big.json" -c 1 -n 200 -warmup 20 -label "$L|bigreq_c1" >> "$RES"
  "$BIN/loadgen" -url "$u" -H "$3" -body "$SMALL" -c 50 -n 5000 -warmup 200 -label "$L|ns16_c50" >> "$RES"
  "$BIN/loadgen" -url "$u" -H "$3" -body "$SMALL_ST" -stream -c 200 -n 8000 -warmup 400 -label "$L|st16_c200" >> "$RES"
}

# 0) CPU profile under load (SCEN=profile): pprof on :8005 while 50 clients send small non-streaming requests
if [ "${SCEN:-full}" = profile ]; then
  for v in $VARIANTS; do
    for s in "${SIDES[@]}"; do
      EXTRA="ENABLE_PPROF=true" start_na "$BIN/$s" "$v" "$OUT/$s-$v-prof.log" || exit 1
      setup_na || { tail -80 "$OUT/$s-$v-prof.log"; exit 1; }
      "$BIN/loadgen" -url http://127.0.0.1:3000/v1/chat/completions -H "Authorization: Bearer $KEY" -body "$SMALL" -c 50 -n 30000 -warmup 500 -label "prof/$s/$v|ns16_c50" >> "$RES" &
      lg=$!
      sleep 3
      curl -sS -o "$OUT/cpu-$s-$v.pprof" "http://127.0.0.1:8005/debug/pprof/profile?seconds=10"
      curl -sS -o "$OUT/mutex-$s-$v.txt" "http://127.0.0.1:8005/debug/pprof/goroutine?debug=1"
      wait $lg
      kill $NA_PID; wait $NA_PID 2>/dev/null
      { echo "### CPU profile $s / $v (10 s under 50 clients)"; echo '```'; go tool pprof -top -nodecount=45 "$BIN/$s" "$OUT/cpu-$s-$v.pprof" 2>&1 | head -60; echo; go tool pprof -top -cum -nodecount=45 "$BIN/$s" "$OUT/cpu-$s-$v.pprof" 2>&1 | sed -n 6,60p; echo '```'; } > "$OUT/prof-$s-$v.md"
      cat "$OUT/prof-$s-$v.md" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
    done
  done
  exit 0
fi

# 1) SQL statements per relay request (DEBUG=true logs every statement with "[rows:")
for v in $VARIANTS; do
  for s in "${SIDES[@]}"; do
    EXTRA="DEBUG=true" start_na "$BIN/$s" "$v" "$OUT/$s-$v-sql.log" || exit 1
    setup_na || { tail -80 "$OUT/$s-$v-sql.log"; exit 1; }
    for kind in ns st; do
      body=$SMALL; [ $kind = st ] && body=$SMALL_ST
      for i in $(seq 1 5); do curl -sS -o /dev/null http://127.0.0.1:3000/v1/chat/completions -H "$J" -H "Authorization: Bearer $KEY" -d "$body"; done
      sleep 1.5
      before=$(grep -c '\[rows:' "$OUT/$s-$v-sql.log")
      lb=$(wc -l < "$OUT/$s-$v-sql.log")
      for i in $(seq 1 50); do curl -sS -o /dev/null http://127.0.0.1:3000/v1/chat/completions -H "$J" -H "Authorization: Bearer $KEY" -d "$body"; done
      sleep 6   # let async log / quota writes land
      after=$(grep -c '\[rows:' "$OUT/$s-$v-sql.log")
      echo "{\"label\":\"sql/$s/$v|$kind\",\"sql_per_req\":$(python3 -c "print(($after-$before)/50)")}" >> "$RES"
      tail -n +$((lb+1)) "$OUT/$s-$v-sql.log" | grep -E '\[rows:' | sed -E 's/^.*\[rows:[^]]*\] //' | sed -E "s/'[^']*'/?/g; s/[0-9]+/N/g" | sort | uniq -c | sort -rn > "$OUT/sql-$s-$v-$kind.txt"
    done
    kill $NA_PID; wait $NA_PID 2>/dev/null
  done
done

[ "${SCEN:-full}" = sqlonly ] && { python3 "$(dirname "$0")/summary.py" "$OUT" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"; exit 0; }

# 2) latency / throughput, sides x variants alternating per round, plus direct
for r in $(seq 1 "$ROUNDS"); do
  scen "r$r/direct/plain" http://127.0.0.1:9100 "Authorization: Bearer sk-fake-upstream"
  for v in $VARIANTS; do
    for s in "${SIDES[@]}"; do
      start_na "$BIN/$s" "$v" "$OUT/$s-$v-r$r.log" || exit 1
      setup_na || { tail -80 "$OUT/$s-$v-r$r.log"; exit 1; }
      scen "r$r/$s/$v" http://127.0.0.1:3000 "Authorization: Bearer $KEY"
      echo "{\"label\":\"r$r/$s/$v|rss_kb\",\"rss_kb\":$(ps -o rss= -p $NA_PID | tr -d ' ')}" >> "$RES"
      kill $NA_PID; wait $NA_PID 2>/dev/null
    done
  done
done
python3 "$(dirname "$0")/summary.py" "$OUT" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
