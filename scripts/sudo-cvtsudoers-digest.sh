#!/bin/bash
# Merge two host-bound sudoers files that differ only in the digest on the
# command ALL, with the base and head cvtsudoers, and show both outputs.
# Then time a large merge to check the extra digest comparison costs nothing.
# usage: sudo-cvtsudoers-digest.sh <base-builddir> <head-builddir> <outdir>
set -u
base=$1 head=$2 out=$3
mkdir -p "$out"
d=sha224:d06a2617c98d377c250edd470fd5e576327748d82915d6e33b5f8db1

cat > "$out/sudoers5" <<EOT
Cmnd_Alias SAFE = ALL
alice ALL = SAFE
bob ALL = (root) $d ALL
EOT
cat > "$out/sudoers6" <<EOT
Cmnd_Alias SAFE = $d ALL
alice ALL = SAFE
bob ALL = (root) ALL
EOT

for v in base head; do
  b=$base; [ $v = head ] && b=$head
  for fmt in sudoers json; do
    "$b/plugins/sudoers/cvtsudoers" -c "" -f $fmt -l /dev/null \
      "xerxes:$out/sudoers5" "xyzzy:$out/sudoers6" > "$out/$v.$fmt" 2> "$out/$v.$fmt.err"
    echo "exit $?" >> "$out/$v.$fmt.err"
  done
done

{
  echo "### merge of xerxes:sudoers5 and xyzzy:sudoers6"
  echo; echo "sudoers5:"; echo '```'; cat "$out/sudoers5"; echo '```'
  echo "sudoers6:"; echo '```'; cat "$out/sudoers6"; echo '```'
  for v in base head; do
    echo "$v cvtsudoers -f sudoers:"; echo '```'; cat "$out/$v.sudoers"; cat "$out/$v.sudoers.err"; echo '```'
  done
  echo "diff base head (-f sudoers):"; echo '```'; diff "$out/base.sudoers" "$out/head.sudoers"; echo '```'
  echo "diff base head (-f json):"; echo '```'; diff "$out/base.json" "$out/head.json"; echo '```'
} >> "$GITHUB_STEP_SUMMARY"

# Timing: two host-bound files with N rules each; half of the users are
# shared, some with a digest on ALL, so both the equal and unequal paths of
# member_equivalent() are taken many times.
echo "### merge timing (seconds, max RSS KB, output md5)" >> "$GITHUB_STEP_SUMMARY"
echo "| rules per file | base | head | same output |" >> "$GITHUB_STEP_SUMMARY"
echo "|---|---|---|---|" >> "$GITHUB_STEP_SUMMARY"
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
    /usr/bin/time -f '%e %M' -o "$out/t.$v" timeout 900 "$b/plugins/sudoers/cvtsudoers" -c "" -f sudoers \
      -l /dev/null "xerxes:$out/big1" "xyzzy:$out/big2" > "$out/big.$v.$n" 2>/dev/null
    row="$row | $(cat "$out/t.$v" | tail -1)"
  done
  if cmp -s "$out/big.base.$n" "$out/big.head.$n"; then row="$row | yes |"; else
    row="$row | no ($(diff "$out/big.base.$n" "$out/big.head.$n" | grep -c '^[<>]') lines differ) |"; fi
  echo "$row" >> "$GITHUB_STEP_SUMMARY"
done
rm -f "$out/big1" "$out/big2"
