#!/bin/bash
# lib/fuse.c readdir at scale: list /big of libfuse-audit-hl-fs.c with N
# entries and time it, in the "no offsets" mode (filler gets off=0, the
# library keeps the listing as a linked list) and in the offset mode.
#
# args: [N ...]   default: 10000 30000 100000 300000
# env:  HL_TIMEOUT per listing, seconds (default 300)
#       HL_MODES   default "list off"; "listplus" adds FUSE_FILL_DIR_PLUS
#       HL_CLIENTS default "ls find" (ls -f: plain getdents;
#                  find -printf %s: getdents + lstat, turns readdirplus on)
set -u

sizes=${*:-10000 30000 100000 300000}
modes=${HL_MODES:-list off}
clients=${HL_CLIENTS:-ls find}
tmo=${HL_TIMEOUT:-300}
here=$(cd "$(dirname "$0")" && pwd)
M=$OUT/mnt
mkdir -p "$M"

san=$( [ -n "${NO_SAN:-}" ] && echo "" || echo "-fsanitize=address,undefined")
# shellcheck disable=SC2046,SC2086
cc -O2 -g $san -Wall $(pkg-config --cflags fuse3) "$here/libfuse-audit-hl-fs.c" \
    -o "$OUT/hlfs" $(pkg-config --libs fuse3) \
    -Wl,-rpath,"$(pkg-config --variable=libdir fuse3)" || exit 1

kernel=$(uname -r)
echo "| mode | client | N | entries seen | seconds | readdir requests | daemon VmHWM MB |" > "$OUT/table.md"
echo "|---|---|---|---|---|---|---|" >> "$OUT/table.md"

fail=0
for mode in $modes; do
    for client in $clients; do
        for n in $sizes; do
            off=0; plus=0
            [ "$mode" = off ] && off=1
            [ "$mode" = listplus ] && plus=1
            log=$OUT/hlfs-$mode-$client-$n.log
            HLFS_N=$n HLFS_OFFSETS=$off HLFS_PLUS=$plus "$OUT/hlfs" -f -d "$M" 2> "$log" &
            pid=$!
            for _ in $(seq 100); do mountpoint -q "$M" && break; sleep 0.1; done
            mountpoint -q "$M" || { echo "mount failed"; tail -20 "$log"; exit 1; }
            # -d output is large; count requests then drop it
            t0=$(date +%s.%N)
            case $client in
            ls)   seen=$(timeout "$tmo" ls -f "$M/big" | wc -l) ;;
            find) seen=$(timeout "$tmo" find "$M/big" -mindepth 1 -maxdepth 1 -printf '%s\n' | wc -l) ;;
            esac
            t1=$(date +%s.%N)
            secs=$(echo "$t1 - $t0" | bc)
            hwm=$(awk '/VmHWM/ {printf "%.0f", $2/1024}' /proc/$pid/status 2>/dev/null)
            "$FUSE_PREFIX/bin/fusermount3" -u "$M" || { sleep 1; "$FUSE_PREFIX/bin/fusermount3" -uz "$M"; }
            wait $pid; rc=$?
            nreq=$(grep -c -E 'opcode: READDIR(PLUS)? ' "$log")
            if grep -q -E 'ERROR: (Address|Leak|Undefined)Sanitizer|runtime error' "$log"; then
                fail=1; cp "$log" "$OUT/sanitizer-$mode-$client-$n.log"
            fi
            [ "$rc" = 0 ] || { echo "daemon exit $rc"; fail=1; }
            # keep only the head of the debug log
            head -c 20000 "$log" > "$log.head"; rm -f "$log"
            echo "| $mode | $client | $n | $seen | $secs | $nreq | $hwm |" | tee -a "$OUT/table.md"
        done
    done
done

{
    echo "### lib/fuse.c readdir at scale (kernel $kernel, sanitizer: ${san:-none})"
    echo
    echo "list = filler gets off=0 (like passthrough/sshfs); off = filler gets offsets"
    echo
    cat "$OUT/table.md"
} > "$OUT/summary.md"
exit $fail
