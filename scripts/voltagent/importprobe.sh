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
