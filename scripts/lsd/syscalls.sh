#!/bin/bash
# syscalls.sh <lsd binary> <label> <data root> <out dir>
# For every (directory, flags) case: total system calls and the per-call breakdown (strace -c),
# plus, for the long listing of flat10k, how many times each file is touched by each call.
set -uo pipefail
bin=$1; label=$2; data=$3; out=$4
mkdir -p "$out"
cases=(
  "flat10k|"
  "flat10k|-1"
  "flat10k|-l"
  "flat10k|-al"
  "mixed|"
  "mixed|-l"
  "mixed|-al"
  "tree|--tree"
  "tree|-lR"
)
printf '| case | %s total syscalls | top calls |\n|---|---|---|\n' "$label" > "$out/$label-summary.md"
for c in "${cases[@]}"; do
  dir=${c%%|*}; flags=${c#*|}
  name=$(echo "$dir $flags" | tr -c 'a-zA-Z0-9\n' '_')
  ( cd "$data" && strace -f -c -U name,calls,errors -S calls -o "$out/$label-$name.strace" "$bin" --color=always --icon=always $flags "$dir" > /dev/null 2>"$out/$label-$name.err" )
  total=$(awk '$1=="total"{print $2}' "$out/$label-$name.strace")
  top=$(awk 'f && $1!="total" && $1!~/^-/ && NF>=2{print $1":"$2} /^-+ /{f=1}' "$out/$label-$name.strace" | head -6 | tr '\n' ' ')
  printf '| `%s %s` | %s | %s |\n' "$dir" "$flags" "$total" "$top" >> "$out/$label-summary.md"
done
# Per-file view: which calls hit file 4242 of flat10k in a long listing, and how often.
( cd "$data" && strace -f -o "$out/$label-flat10k-al.raw" "$bin" --color=always --icon=always -al flat10k > /dev/null 2>&1 )
{ echo "calls naming flat10k/4242 in \`lsd -al\` ($label):"; grep -E '"(flat10k/)?4242"' "$out/$label-flat10k-al.raw" | sed -E 's/^[0-9]+ +//' | cut -c1-160; } > "$out/$label-file4242.txt"
cat "$out/$label-summary.md" "$out/$label-file4242.txt"
