#!/bin/bash
# Run one plugins/sudoers regress group (regress/harness -v <group>) in
# each built sudo tree, with the locale "make check" picks.  The summary
# gets each tree's harness result and, for the tests named in <show>,
# the exit status line plus the raw stdout and stderr the test produced.
# Writes "<tree> <harness exit>" lines to <status-file>.
# usage: sudo-regress-group-ab.sh <group> "<show>" <status-file> <tree>...
set -u
group=$1 show=$2 status=$3
shift 3
sum=$GITHUB_STEP_SUMMARY
l=$(locale -a 2>&1 | grep -E -i '^C\.UTF-?8$' | sed 1q); [ -n "$l" ] || l=C
: > "$status"
for t in "$@"; do
  name=$(basename "$t")
  log="$t/harness-$group.log"
  (cd "$t/plugins/sudoers" && env -u LANG -u LANGUAGE LC_ALL="$l" ./regress/harness -v "$group") > "$log" 2>&1
  rc=$?
  echo "$name $rc" >> "$status"
  {
    echo "#### $name: $(git -C "$t" log -1 --format='%h %s'), harness exit $rc"
    echo '```'
    grep -E 'FAIL|tests run' "$log"
    for x in $show; do
      for f in out err; do
        p="$t/plugins/sudoers/regress/$group/$x.$f"
        echo "--- $x.$f ($(wc -c < "$p") bytes):"
        cat -v "$p"
      done
    done
    echo '```'
  } | tee -a "$sum"
done
