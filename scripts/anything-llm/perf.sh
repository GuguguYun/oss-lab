#!/bin/bash
# AnythingLLM server: startup, memory, developer-API chat overhead and how it changes as a workspace
# fills up, against fakellm (generic OpenAI provider + generic OpenAI embedder): no real key.
# usage: perf.sh <bin dir with fakellm loadgen> <anything-llm checkout> <out dir>
set -u
BIN=$(cd "$1" && pwd); SRC=$(cd "$2" && pwd); OUT=$(mkdir -p "$3" && cd "$3" && pwd)
HERE=$(cd "$(dirname "$0")" && pwd)
ROUNDS=${ROUNDS:-3}
RES=$OUT/load.ndjson; : > "$RES"
FILL=${FILL:-1}   # 0 = skip filling the workspace to 5k / 10k chats
LG() { timeout 900 "$BIN/loadgen" "$@"; echo "done: ${*: -1}" >&2; }
"$BIN/fakellm" -addr :9100 -cap "${CAP:-0}" > "$OUT/fakellm.log" 2>&1 &
for _ in $(seq 1 100); do curl -fsS -o /dev/null http://127.0.0.1:9100/health && break; sleep 0.05; done

S=$SRC/server
write_env() { # $1 storage dir
  cat > "$S/.env" <<EOF
SERVER_PORT=3001
JWT_SECRET=bench-jwt-secret-0123456789
SIG_KEY=bench-sig-key-0123456789-0123456789
SIG_SALT=bench-sig-salt-0123456789-0123456789
STORAGE_DIR=$1
DATABASE_URL=file:$1/anythingllm.db
LLM_PROVIDER=generic-openai
GENERIC_OPEN_AI_BASE_PATH=http://127.0.0.1:9100/v1
GENERIC_OPEN_AI_MODEL_PREF=gpt-4o-mini
GENERIC_OPEN_AI_MODEL_TOKEN_LIMIT=${TOKEN_LIMIT:-8192}
GENERIC_OPEN_AI_API_KEY=sk-fake
EMBEDDING_ENGINE=generic-openai
EMBEDDING_BASE_PATH=http://127.0.0.1:9100/v1
EMBEDDING_MODEL_PREF=text-embedding-3-small
GENERIC_OPEN_AI_EMBEDDING_API_KEY=sk-fake
VECTOR_DB=lancedb
DISABLE_TELEMETRY=true
EOF
}

start_server() { # $1 log; sets SPID, STARTUP_MS
  local t0; t0=$(date +%s%N)
  (cd "$S" && NODE_ENV=production exec node ${NODE_FLAGS:-} index.js) > "$1" 2>&1 &
  SPID=$!
  for _ in $(seq 1 1200); do curl -fsS -o /dev/null http://127.0.0.1:3001/api/ping 2>/dev/null && break; sleep 0.05; done
  STARTUP_MS=$(( ($(date +%s%N) - t0) / 1000000 ))
}

setup() {
  KEY=$(curl -sS -X POST http://127.0.0.1:3001/api/system/generate-api-key -H 'Content-Type: application/json' -d '{}' | jq -r '.apiKey.secret // empty')
  [ -n "$KEY" ] || { echo "no api key"; return 1; }
  SLUG=$(curl -sS -X POST http://127.0.0.1:3001/api/v1/workspace/new -H "Authorization: Bearer $KEY" -H 'Content-Type: application/json' -d '{"name":"bench"}' | jq -r '.workspace.slug // empty')
  [ -n "$SLUG" ] || { echo "no workspace"; return 1; }
  local probe; probe=$(curl -sS -X POST "http://127.0.0.1:3001/api/v1/workspace/$SLUG/chat" -H "Authorization: Bearer $KEY" -H 'Content-Type: application/json' -d '{"message":"hello","mode":"chat"}')
  jq -e '.textResponse' <<< "$probe" > /dev/null || { echo "probe failed: $probe" | head -c 800; return 1; }
}

DIRECT_ST='{"model":"gpt-4o-mini","max_tokens":16,"stream":true,"messages":[{"role":"user","content":"hello"}]}'
DIRECT_NS='{"model":"gpt-4o-mini","max_tokens":16,"messages":[{"role":"user","content":"hello"}]}'
CHAT='{"message":"hello there","mode":"chat"}'

for r in $(seq 1 "$ROUNDS"); do
  "$BIN/loadgen" -url http://127.0.0.1:9100/v1/chat/completions -body "$DIRECT_NS" -c 1 -n 300 -warmup 20 -label "r$r/direct|ns_c1" >> "$RES"
  "$BIN/loadgen" -url http://127.0.0.1:9100/v1/chat/completions -body "$DIRECT_ST" -stream -c 1 -n 300 -warmup 20 -label "r$r/direct|st_c1" >> "$RES"
  st=$OUT/storage-r$r; rm -rf "$st"; mkdir -p "$st"; write_env "$st"
  (cd "$S" && node prisma/migrate.js "$st/anythingllm.db" > "$OUT/migrate-r$r.log" 2>&1) || { cat "$OUT/migrate-r$r.log"; exit 1; }
  start_server "$OUT/server-r$r.log"
  echo "{\"label\":\"r$r/server|startup\",\"startup_ms\":$STARTUP_MS,\"rss_kb\":$(ps -o rss= -p $SPID | tr -d ' ')}" >> "$RES"
  setup || { tail -60 "$OUT/server-r$r.log"; exit 1; }
  H="Authorization: Bearer $KEY"; U=http://127.0.0.1:3001/api/v1/workspace/$SLUG
  LG -url "$U/chat" -H "$H" -body "$CHAT" -c 1 -n 200 -warmup 10 -label "r$r/allm|chat_c1" >> "$RES"
  LG -url "$U/stream-chat" -H "$H" -body "$CHAT" -stream -c 1 -n 200 -warmup 10 -label "r$r/allm|stream_c1" >> "$RES"
  LG -url "$U/stream-chat" -H "$H" -body "$CHAT" -stream -c 16 -n 800 -warmup 20 -label "r$r/allm|stream_c16" >> "$RES"
  # the workspace now holds ~1,250 chats; fill it to ~5,000 and ~10,000 and measure again
  [ "$FILL" = 1 ] && for target in 5000 10000; do
    LG -url "$U/chat" -H "$H" -body "$CHAT" -c 16 -n $((target - 1250 - (target == 10000 ? 3750 : 0))) -warmup 0 -label "r$r/allm|fill$target" >> "$RES"
    LG -url "$U/chat" -H "$H" -body "$CHAT" -c 1 -n 100 -warmup 5 -label "r$r/allm|chat_c1_at$target" >> "$RES"
    LG -method GET -url "$U/chats" -H "$H" -c 1 -n 10 -warmup 1 -label "r$r/allm|list_chats_at$target" >> "$RES"
  done
  echo "{\"label\":\"r$r/server|rss_after\",\"rss_kb\":$(ps -o rss= -p $SPID | tr -d ' ')}" >> "$RES"
  kill -INT $SPID; wait $SPID 2>/dev/null
done
for f in "$S"/prof/*.cpuprofile; do
  [ -f "$f" ] || continue
  { echo "### CPU profile $(basename "$f")"; echo '```'; python3 "$HERE/cpuprof_top.py" "$f" 35; echo '```'; } >> "$OUT/cpuprof.md"
done
[ -f "$OUT/cpuprof.md" ] && cat "$OUT/cpuprof.md" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
python3 "$HERE/summary.py" "$OUT" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
