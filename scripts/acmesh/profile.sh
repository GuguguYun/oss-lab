#!/bin/bash
# profile.sh <label> <acme.sh src> <outdir> <N>: where does "--cron" spend its
# time per not-due certificate? N cloned cert dirs (see perf.sh); one run under
# strace (programs started, by name) and one under bash xtrace with
# EPOCHREALTIME (wall time attributed to the acme.sh function on each line).
set -u
label=$1 src=$2 out=$3 N=$4
mkdir -p "$out"; home=$(mktemp -d /tmp/le.XXXXXX); log=$out/log.txt
export HTTPS_INSECURE=1
acme() { bash "$src/acme.sh" --home "$home" --config-home "$home" "$@" >>"$log" 2>&1; }
acme --set-default-ca --server https://localhost:14000/dir
acme --register-account -m acme@example.test
acme --issue --standalone --httpport 5002 -d h.example.test
src_dir=$(ls -d "$home"/h.example.test*); sfx=${src_dir##*h.example.test}
for i in $(seq "$N"); do
  d="$home/h$i.example.test$sfx"; cp -r "$src_dir" "$d"
  for f in "$d"/h.example.test.*; do mv "$f" "${f/h.example.test./h$i.example.test.}"; done
  sed -i "s/h\.example\.test/h$i.example.test/g" "$d/h$i.example.test.conf"
done
acme --cron
strace -f -qq -e trace=execve -o "$out/strace.txt" bash "$src/acme.sh" --home "$home" --config-home "$home" --cron >>"$log" 2>&1
total=$(grep -c 'execve(' "$out/strace.txt")
{
  echo "$label: $((N + 1)) certs, programs started by one --cron: $total ($((total / (N + 1))) per cert)"
  grep -o 'execve("[^"]*"' "$out/strace.txt" | sed 's/execve("//;s/"$//' | xargs -n1 basename | sort | uniq -c | sort -rn | head -15
} | tee "$out/execs.txt"
PS4='+${EPOCHREALTIME} ${FUNCNAME[0]:-main} ' bash -x "$src/acme.sh" --home "$home" --config-home "$home" --cron >/dev/null 2>"$out/xtrace.txt"
awk '/^\+*[0-9]+\.[0-9]+ / { sub(/^\++/, ""); t=$1; f=$2; if (pt) { d[pf]+=t-pt; n[pf]++ } pt=t; pf=f }
     END { for (k in d) printf "%9.3f s %7d lines  %s\n", d[k], n[k], k }' "$out/xtrace.txt" | sort -rn | head -25 | tee "$out/functions.txt"
