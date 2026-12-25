#!/bin/bash
# What does `import('@voltagent/core')` load? Files opened per package (strace), network
# connects during import, and import time of each heavy dependency on its own.
# Run in a directory with node_modules installed.
set -u
mods=${1:-@voltagent/core}
for m in $mods; do
  strace -f -qq -e trace=openat,connect -o /tmp/imp.trace node --input-type=module -e "await import('$m')" >/dev/null 2>&1
  echo "### files opened while importing $m"
  echo
  echo "- total openat under node_modules: $(grep -v ENOENT /tmp/imp.trace | grep -c 'node_modules/')  (ENOENT probes: $(grep -c ENOENT /tmp/imp.trace))"
  echo "- connect() calls: $(grep -c 'connect(' /tmp/imp.trace)"
  grep 'connect(' /tmp/imp.trace | grep -o 'sa_family=[A-Z_0-9]*\|sin6\?_port=htons([0-9]*)\|inet_addr("[^"]*")\|sun_path="[^"]*"\|inet_pton([^)]*)' | paste -sd' ' | fold -w 300 | sed 's/^/  - /'
  echo
  echo '| package | files opened |'
  echo '|---|---|'
  grep -v ENOENT /tmp/imp.trace | grep -o 'node_modules/\(@[^/]*/\)\?[^/"]*' | sort | uniq -c | sort -rn | head -30 | awk '{printf "| %s | %s |\n", $2, $1}'
  echo
done
echo "### import time of single dependencies (new node process, median of 11, ms)"
echo
echo '| module | ms |'
echo '|---|---|'
for m in "@opentelemetry/api" "@opentelemetry/sdk-trace-node" "@opentelemetry/sdk-trace-base" "@opentelemetry/exporter-trace-otlp-http" "@opentelemetry/exporter-logs-otlp-http" "@opentelemetry/sdk-logs" "@modelcontextprotocol/sdk/client/index.js" "@modelcontextprotocol/sdk/server/mcp.js" "fast-glob" "gray-matter" "micromatch" "zod-from-json-schema" "@voltagent/internal" "ai" "@voltagent/core"; do
  [ -e node_modules/${m%%/client*} ] || [ -e "node_modules/$m" ] || [ -e "node_modules/$(echo $m | cut -d/ -f1-2)" ] || { echo "| $m | not installed |"; continue; }
  ts=()
  for i in $(seq 11); do
    s=$(date +%s%N); node --input-type=module -e "await import('$m')" >/dev/null 2>&1 || { ts=(); break; }; e=$(date +%s%N)
    ts+=($(( (e - s) / 1000000 )))
  done
  if [ ${#ts[@]} -eq 0 ]; then echo "| $m | import failed |"; continue; fi
  med=$(printf '%s\n' "${ts[@]}" | sort -n | sed -n 6p)
  echo "| $m | $med |"
done

echo
echo "### cold start: new node process -> import -> one generateText against the fake server -> exit (median of 11, ms)"
echo
cat > cold-ai.mjs <<'JS'
const { generateText } = await import("ai");
const { createOpenAI } = await import("@ai-sdk/openai");
const model = createOpenAI({ baseURL: "http://127.0.0.1:18080/v1", apiKey: "fake" }).chat("fake-model");
await generateText({ model, prompt: "hi" });
process.exit(0);
JS
cat > cold-volt.mjs <<'JS'
const { Agent } = await import("@voltagent/core");
const { createOpenAI } = await import("@ai-sdk/openai");
const model = createOpenAI({ baseURL: "http://127.0.0.1:18080/v1", apiKey: "fake" }).chat("fake-model");
const agent = new Agent({ name: "a", instructions: "You are helpful.", model, memory: false });
await agent.generateText("hi");
process.exit(0);
JS
echo '| script | ms |'
echo '|---|---|'
for f in cold-ai.mjs cold-volt.mjs; do
  ts=()
  for i in $(seq 11); do s=$(date +%s%N); node $f >/dev/null 2>/tmp/cold.err || { cat /tmp/cold.err | tail -5; break; }; e=$(date +%s%N); ts+=($(( (e - s) / 1000000 ))); done
  echo "| $f | $(printf '%s\n' "${ts[@]}" | sort -n | sed -n 6p) |"
done
strace -f -qq -e trace=connect -o /tmp/cold.trace node cold-volt.mjs >/dev/null 2>&1
echo
echo "- connect() during cold-volt.mjs: $(grep -c 'connect(' /tmp/cold.trace)"
grep 'connect(' /tmp/cold.trace | grep -o 'sin6\?_port=htons([0-9]*)\|inet_addr("[^"]*")\|sun_path="[^"]*"' | sort | uniq -c | sed 's/^/  - /'

echo
echo "### model registry refresh at import (NODE_ENV not production): first run vs cached vs NODE_ENV=production"
echo
med() { sort -n | sed -n "$(( ($1 + 1) / 2 ))p"; }
timeit() { # n cmd...
  local n=$1; shift; local ts=()
  for i in $(seq $n); do s=$(date +%s%N); "$@" >/dev/null 2>&1; e=$(date +%s%N); ts+=($(( (e - s) / 1000000 ))); done
  printf '%s\n' "${ts[@]}" | med $n
}
rm -rf ~/.voltagent node_modules/@voltagent/core/dist/registries/*.json 2>/dev/null
s=$(date +%s%N); node --input-type=module -e "await import('@voltagent/core')" >/dev/null 2>&1; e=$(date +%s%N)
echo "- first import with no cache (downloads models.dev): $(( (e - s) / 1000000 )) ms"
echo "- files written: $(find ~/.voltagent node_modules/@voltagent/core/dist/registries -type f -newer cold-ai.mjs 2>/dev/null | xargs -r ls -l | awk '{print $5, $9}' | paste -sd';')"
echo "- models.dev/api.json size: $(curl -s https://models.dev/api.json | wc -c) bytes"
echo
echo '| case | import only ms | cold start to first answer ms |'
echo '|---|---|---|'
echo "| default (cache present) | $(timeit 11 node --input-type=module -e "await import('@voltagent/core')") | $(timeit 11 node cold-volt.mjs) |"
echo "| NODE_ENV=production | $(timeit 11 env NODE_ENV=production node --input-type=module -e "await import('@voltagent/core')") | $(timeit 11 env NODE_ENV=production node cold-volt.mjs) |"
echo "| ai SDK only | $(timeit 11 node --input-type=module -e "await import('ai'); await import('@ai-sdk/openai')") | $(timeit 11 node cold-ai.mjs) |"
