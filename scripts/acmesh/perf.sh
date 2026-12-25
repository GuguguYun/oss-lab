#!/bin/bash
# perf.sh <label> <acme.sh src> <outdir> <N> <delays "0 25"> <runs>
# One real cert from pebble, cloned into N cert dirs (different names, same
# cert), then "acme.sh --cron" over them when none is due, timed <runs>
# times per added loopback delay (tc netem, one way, ms); pebble requests
# of the last run are counted by endpoint.
set -u
label=$1 src=$2 out=$3 N=$4 delays=$5 runs=$6
mkdir -p "$out"; home=$(mktemp -d /tmp/le.XXXXXX); log=$out/log.txt sum=$out/summary.txt
export HTTPS_INSECURE=1
acme() { timeout 3000 bash "$src/acme.sh" --home "$home" --config-home "$home" "$@" >>"$log" 2>&1; }
acme --set-default-ca --server https://localhost:14000/dir
acme --register-account -m acme@example.test
acme --issue --standalone --httpport 5002 -d h.example.test || { echo "$label issue failed" | tee -a "$sum"; exit 1; }
src_dir=$(ls -d "$home"/h.example.test*)
sfx=${src_dir##*h.example.test}
for i in $(seq "$N"); do
  d="$home/h$i.example.test$sfx"; cp -r "$src_dir" "$d"
  for f in "$d"/h.example.test.*; do mv "$f" "${f/h.example.test./h$i.example.test.}"; done
  sed -i "s/h\.example\.test/h$i.example.test/g" "$d/h$i.example.test.conf"
done
for dl in $delays; do
  [ "$dl" != 0 ] && sudo tc qdisc add dev lo root netem delay "${dl}ms"
  ts=""
  for r in $(seq "$runs"); do
    l0=$(wc -l </opt/pebble/pebble.log)
    t0=$(date +%s.%N); acme --cron; rc=$?; t1=$(date +%s.%N)
    ts="$ts $(echo "$t1 - $t0" | bc | cut -c1-6)"
  done
  reqs=$(tail -n +"$((l0 + 1))" /opt/pebble/pebble.log | grep -o -E '(GET|POST|HEAD) /[a-z-]+' | sort | uniq -c | awk '{printf "%s %s=%s; ", $2, $3, $1}')
  med=$(echo $ts | tr ' ' '\n' | sort -n | awk '{a[NR]=$1} END{print a[int((NR+1)/2)]}')
  printf '%-5s certs=%-4s delay=%-3sms rc=%s median=%ss runs=[%s ] last-run requests: %s\n' "$label" "$((N + 1))" "$dl" "$rc" "$med" "$ts" "$reqs" | tee -a "$sum"
  [ "$dl" != 0 ] && sudo tc qdisc del dev lo root
done
grep -c 'Skipping. Next renewal' "$log" | sed "s/^/$label skipped lines: /" | tee -a "$sum"
