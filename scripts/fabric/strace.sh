#!/bin/bash
# syscall profile of a few fabric commands (HOME prepared by bench.py)
set -u
exe=$1; out=$2
export HOME=/tmp/fhome
for c in "--version" "-l" "-p summarize" "-p summarize -m fake-model"; do
  tag=$(echo "$c" | tr ' -' '__')
  echo hello | strace -f -qq -c -o "$out/strace-c$tag.txt" $exe $c >/dev/null 2>&1
  echo hello | strace -f -qq -e trace=openat,connect -o "$out/strace-f$tag.txt" $exe $c >/dev/null 2>&1
  echo "### fabric $c"
  echo '```'
  head -12 "$out/strace-c$tag.txt"
  echo "openat: $(grep -c 'openat(' "$out/strace-f$tag.txt")  connect: $(grep -c 'connect(' "$out/strace-f$tag.txt")  (patterns dir opens: $(grep -c '/patterns/' "$out/strace-f$tag.txt"))"
  grep 'connect(' "$out/strace-f$tag.txt" | grep -o 'sin_port=htons([0-9]*)\|sun_path="[^"]*"' | sort | uniq -c
  echo '```'
done
