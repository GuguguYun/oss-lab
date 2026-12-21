#!/bin/bash
# A/B on one machine: run libfuse-audit-uring-mw.sh against tree A and then
# tree B (needs ref_b), each with its own libfuse, and put both tables side
# by side in the summary.
#
# args: passed on to libfuse-audit-uring-mw.sh ([max_write ...])
set -u

D=$(dirname "$0")
TOP=$OUT
rc=0

[ -n "${FUSE_BUILD_B:-}" ] || { echo "needs ref_b"; exit 1; }

for side in a b; do
    if [ "$side" = a ]; then
        src=$FUSE_SRC build=$FUSE_BUILD prefix=$FUSE_PREFIX
    else
        src=$FUSE_SRC_B build=$FUSE_BUILD_B prefix=$FUSE_PREFIX_B
    fi
    mkdir -p "$TOP/$side"
    pc=$(dirname "$(find "$prefix" -name fuse3.pc | head -n 1)")
    # shellcheck disable=SC2068 # pass the max_write list on as words
    OUT=$TOP/$side FUSE_SRC=$src FUSE_BUILD=$build FUSE_PREFIX=$prefix \
        PKG_CONFIG_PATH=$pc bash "$D/libfuse-audit-uring-mw.sh" $@ \
        > "$TOP/$side/mw.out" 2>&1 || rc=1
done

{
    for side in a b; do
        if [ "$side" = a ]; then src=$FUSE_SRC; else src=$FUSE_SRC_B; fi
        echo "## tree $side: $(git -C "$src" log -1 --format='%h %s' 2>/dev/null)"
        echo
        sed '/^#### passthrough_hp log excerpts/,$d' "$TOP/$side/summary.md" 2>/dev/null ||
            tail -20 "$TOP/$side/mw.out"
        grep -m4 -h -E 'Assertion|exceeds buffer size' "$TOP/$side"/*.log 2>/dev/null |
            cut -c1-200 | head -8 | sed "s/^/    /"
        echo
    done
} > "$TOP/summary.md"
cat "$TOP/summary.md"
exit $rc
