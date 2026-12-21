#!/bin/bash
# Hand a fuse service server (test/test_service) a crafted argv memfd the way
# a malicious mount helper could, and record the server's peak memory.
#
# args: cases as mode:argc (default below); SVC_SIZE sets the memfd size.
set -u

D=$(cd "$(dirname "$0")" && pwd)
SUM=$OUT/summary.md
ACT=$FUSE_SRC/test/cases/lib/socket_activate.py
SIZE=${SVC_SIZE:-2000000}
CASES=${*:-honest:1000 overlap:10 overlap:100 overlap:1000 overlap:4000}

cc -O2 -g "$D/libfuse-audit-opt-svcargs.c" -o "$OUT/opt-svcargs" || exit 1

run_cases()
{
    local tag=$1 srv=$2
    echo "#### $tag: $srv" >> "$SUM"
    echo >> "$SUM"
    echo "| mode | memfd bytes | argc | helper view (s, VmHWM kB) | server max RSS kB | server says |" >> "$SUM"
    echo "|---|---|---|---|---|---|" >> "$SUM"
    for c in $CASES; do
        local mode=${c%%:*} n=${c##*:}
        local sock=$OUT/svc-$tag.sock log=$OUT/svc-$tag-$mode-$n.log apid line rss says
        rm -f "$sock"
        /usr/bin/time -v python3 "$ACT" "$sock" "$srv" mount dir > "$log" 2>&1 &
        apid=$!
        for _ in $(seq 100); do grep -q '^listening' "$log" && break; sleep 0.1; done
        line=$("$OUT/opt-svcargs" "$sock" "$mode" "$SIZE" "$n" 2>&1 | tail -n 1)
        for _ in $(seq 900); do kill -0 $apid 2> /dev/null || break; sleep 0.1; done
        pkill -f "$srv mount dir" 2> /dev/null
        wait $apid 2> /dev/null
        rss=$(grep 'Maximum resident' "$log" | awk '{print $NF}')
        says=$(grep -m2 -E 'fuse:|result:|AddressSanitizer|LeakSanitizer|out of memory|Killed|signal' "$log" |
               tr '\n|' '  ' | head -c 200)
        set -- $line
        echo "| $mode | $SIZE | $n | ${5:-?} s, ${6:-?} | ${rss:-?} | $says |" >> "$SUM"
    done
    echo >> "$SUM"
}

{
    echo "### service argv memfd ($(uname -r))"
    echo
    echo "- runner: $(nproc) cpus, $(grep MemTotal /proc/meminfo)"
    echo "- getconf ARG_MAX (the server's FUSE_SERVICE_MAX_ARGV_SIZE): $(getconf ARG_MAX)"
    echo
} > "$SUM"

run_cases a "$FUSE_BUILD/test/test_service"
if [ -n "${FUSE_BUILD_B:-}" ]; then
    run_cases b "$FUSE_BUILD_B/test/test_service"
fi
cat "$SUM"
exit 0
