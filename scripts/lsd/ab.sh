#!/bin/bash
# ab.sh <data root> <out dir> <rounds> <runs> side=cmdprefix ...
# Times every case for every side with hyperfine; sides alternate inside each round so runner drift
# hits all of them alike. Each side is "label=command prefix", the case flags and directory are appended.
set -uo pipefail
data=$1; out=$2; rounds=$3; runs=$4; shift 4
sides=("$@")
cases=("flat10k|" "flat10k|-l" "flat10k|-al" "mixed|-al" "tree|--tree" "tree|-lR")
mkdir -p "$out"
cd "$data"
for r in $(seq 1 "$rounds"); do
  for c in "${cases[@]}"; do
    dir=${c%%|*}; flags=${c#*|}
    for s in "${sides[@]}"; do
      label=${s%%=*}; cmd=${s#*=}
      case "$label:$flags" in ls:--tree*) continue;; esac
      f=$(echo "$label $dir $flags" | tr -c 'a-zA-Z0-9\n' '_')
      hyperfine -N --warmup 3 --runs "$runs" --export-json "$out/r$r-$f.json" "$cmd $flags $dir" > /dev/null 2>&1 \
        || echo "hyperfine failed: $label $dir $flags" >&2
    done
  done
done
