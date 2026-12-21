#!/bin/bash
# Run regress scripts taken from the head tree against the base and head
# builds; optionally time cvtsudoers on two large host-bound files.
# The summary only has exit codes, hashes and timings; outputs go to $out.
# usage: sudo-regress-ab.sh <base-dir> <head-dir> <out-dir> "<tests>" <bench>
set -u
base=$1 head=$2 out=$3 tests=$4 bench=$5
mkdir -p "$out"
sum=$GITHUB_STEP_SUMMARY
san='ERROR: (Address|Leak)Sanitizer|runtime error:'

echo "| test | build | exit | stdout md5 | matches .out.ok | sanitizer reports |" >> "$sum"
echo "|---|---|---|---|---|---|" >> "$sum"
for t in $tests; do
  name=$(basename "$t" .sh); dir=$(dirname "$t")
  for v in base head; do
    b=$base; [ $v = head ] && b=$head
    TESTDIR="$head/$dir" CVTSUDOERS="$b/plugins/sudoers/cvtsudoers" \
      VISUDO="$b/plugins/sudoers/visudo" TESTSUDOERS="$b/plugins/sudoers/testsudoers" \
      sh "$head/$t" > "$out/$v.$name.out" 2> "$out/$v.$name.err"
    rc=$?
    ok=n/a
    [ -f "$head/$dir/$name.out.ok" ] && { cmp -s "$out/$v.$name.out" "$head/$dir/$name.out.ok" && ok=yes || ok=no; }
    echo "| $name | $v | $rc | $(md5sum < "$out/$v.$name.out" | cut -c1-12) | $ok | $(grep -cE "$san" "$out/$v.$name.err") |" >> "$sum"
  done
done

[ "$bench" = true ] || exit 0
echo >> "$sum"
echo "large two-file cvtsudoers merge: seconds, max RSS KB" >> "$sum"
echo >> "$sum"
echo "| rules per file | base | head | outputs identical |" >> "$sum"
echo "|---|---|---|---|" >> "$sum"
d=sha224:d06a2617c98d377c250edd470fd5e576327748d82915d6e33b5f8db1
for n in 1000 4000 16000; do
  python3 - "$n" "$out/big1" "$out/big2" "$d" <<'PY'
import sys
n, f1, f2, d = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
with open(f1, "w") as a, open(f2, "w") as b:
    for i in range(n):
        a.write(f"u{i} ALL = (root) {d + ' ' if i % 3 == 0 else ''}ALL\n")
        j = i + n // 2
        b.write(f"u{j} ALL = (root) {d + ' ' if j % 5 == 0 else ''}ALL\n")
PY
  row="| $n"
  for v in base head; do
    b=$base; [ $v = head ] && b=$head
    /usr/bin/time -f '%e s, %M KB' -o "$out/time.$v" timeout 900 "$b/plugins/sudoers/cvtsudoers" -c "" \
      -f sudoers -l /dev/null "h1:$out/big1" "h2:$out/big2" > "$out/big.$v.$n" 2> "$out/big.$v.$n.err"
    row="$row | $(tail -1 "$out/time.$v")"
  done
  if cmp -s "$out/big.base.$n" "$out/big.head.$n"; then row="$row | yes |"
  else row="$row | no, $(diff "$out/big.base.$n" "$out/big.head.$n" | grep -c '^[<>]') lines |"; fi
  echo "$row" >> "$sum"
done
rm -f "$out/big1" "$out/big2"
