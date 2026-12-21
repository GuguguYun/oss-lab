#!/bin/bash
# fuse io-uring queue depth edges and a ring setup that the kernel refuses.
#
# Each case mounts example/passthrough_hp --nopassthrough with
# FUSE_URING_ENABLE=1 and some FUSE_URING_QUEUE_DEPTH, under strace (close,
# io_uring_setup, eventfd2), with stdin opened on a marker file so a stray
# close(0) shows. Then: which transport came up, what fd 0 of the daemon is
# now, RSS and mapping count, a write/read check, 16 parallel writers, unmount
# and exit code.
#
# args: [case ...]  (default: all)
set -u

M=$OUT/mnt
SRC=$OUT/src
mkdir -p "$M" "$SRC"
FM=$FUSE_PREFIX/bin/fusermount3
echo marker > "$OUT/stdin-marker"

# label | env | passthrough_hp options | sysctl io_uring_disabled
CASES=(
    "qd0|FUSE_URING_QUEUE_DEPTH=0||"
    "qd1|FUSE_URING_QUEUE_DEPTH=1||"
    "qd2|FUSE_URING_QUEUE_DEPTH=2||"
    "qd-abc|FUSE_URING_QUEUE_DEPTH=abc||"
    "qd-neg1|FUSE_URING_QUEUE_DEPTH=-1 ASAN_OPTIONS=detect_leaks=1:allocator_may_return_null=1||"
    "qd1-bufpool|FUSE_URING_QUEUE_DEPTH=1 FUSE_URING_BUFPOOL=1||"
    "qd4096-bufpool-1M|FUSE_URING_QUEUE_DEPTH=4096 FUSE_URING_BUFPOOL=1|--max-write=1048576|"
    "qd32767-4k|FUSE_URING_QUEUE_DEPTH=32767|--max-write=4096|"
    "qd32767-4k-bufpool|FUSE_URING_QUEUE_DEPTH=32767 FUSE_URING_BUFPOOL=1|--max-write=4096|"
    "qd32768-4k|FUSE_URING_QUEUE_DEPTH=32768|--max-write=4096|"
    "qd100000-4k|FUSE_URING_QUEUE_DEPTH=100000|--max-write=4096|"
    "disabled2|FUSE_URING_QUEUE_DEPTH=8||2"
    "disabled1|FUSE_URING_QUEUE_DEPTH=8||1"
)

want=" ${*:-all} "

wait_mount() {
    for _ in $(seq 600); do mountpoint -q "$M" && return 0; sleep 0.1; done
    return 1
}

{
echo "### io-uring queue depth edges"
echo
echo "kernel $(uname -r), nproc $(nproc), $(grep MemTotal /proc/meminfo | tr -s ' ')"
echo
echo "| case | mount s | transport | daemon fd 0 | close(0) calls | io_uring_setup failures | RSS MB | maps | rw check | 16 writers | unmount | rc | san lines |"
echo "|---|---|---|---|---|---|---|---|---|---|---|---|---|"
} > "$OUT/summary.md"

for c in "${CASES[@]}"; do
    IFS='|' read -r label envs hpopts dis <<< "$c"
    case $want in *" all "*|*" $label "*) ;; *) continue ;; esac

    [ -z "$dis" ] || sudo sysctl -q -w kernel.io_uring_disabled="$dis"
    log=$OUT/qd-$label.log
    st=$OUT/qd-$label.strace
    t0=$(date +%s.%N)
    # shellcheck disable=SC2086
    env $envs FUSE_URING_ENABLE=1 FUSE_INIT_STATUS=1 \
        strace -f --seccomp-bpf -qq -e trace=close,io_uring_setup,eventfd2 -o "$st" \
        "$FUSE_BUILD/example/passthrough_hp" --foreground --nopassthrough $hpopts \
        "$SRC" "$M" < "$OUT/stdin-marker" > "$log" 2>&1 &
    spid=$!
    if wait_mount; then
        mt=$(awk -v a="$t0" -v b="$(date +%s.%N)" 'BEGIN { printf "%.1f", b - a }')
        dpid=$(pgrep -P "$spid" -n)
        fd0=$(readlink "/proc/$dpid/fd/0" 2> /dev/null || echo CLOSED)
        rss=$(awk '/VmRSS/ {printf "%d", $2/1024}' "/proc/$dpid/status")
        maps=$(wc -l < "/proc/$dpid/maps")
        head -c 4M /dev/urandom > "$OUT/rw.src"
        if cp "$OUT/rw.src" "$M/rw" && cmp -s "$OUT/rw.src" "$M/rw"; then rw=ok; else rw=BAD; fi
        t1=$(date +%s)
        wp=()
        for i in $(seq 16); do
            timeout 120 dd if=/dev/zero of="$M/w$i" bs=64k count=64 status=none &
            wp+=($!)
        done
        wrc=0
        for p in "${wp[@]}"; do wait "$p" || wrc=$((wrc + 1)); done
        wr="$(( $(date +%s) - t1 ))s fail=$wrc"
        rm -f "$M"/w* "$M/rw"
        "$FM" -u "$M" 2> /dev/null || "$FM" -u -z "$M"
        um=ok
    else
        mt=timeout; fd0=-; rss=-; maps=-; rw=-; wr=-; um="no mount"
    fi
    for _ in $(seq 300); do kill -0 "$spid" 2> /dev/null || break; sleep 0.1; done
    if kill -0 "$spid" 2> /dev/null; then
        um="$um, HUNG"
        pkill -9 -P "$spid"; kill -9 "$spid"
    fi
    wait "$spid"; rc=$?
    [ -z "$dis" ] || sudo sysctl -q -w kernel.io_uring_disabled=0

    tr=$(grep -m1 -o 'FUSE_INIT: io_uring=[^ ]*' "$log" | sed 's/FUSE_INIT: //')
    bp=$(grep -m1 -o 'io_uring_bufpool=off[^ ]*' "$log")
    c0=$(grep -c -E 'close\(0\)' "$st")
    sf=$(grep -c -E 'io_uring_setup\(.*= -1' "$st")
    sn=$(grep -c -E 'ERROR: AddressSanitizer|runtime error:|LeakSanitizer' "$log")
    echo "| $label | $mt | $tr $bp | $fd0 | $c0 | $sf | $rss | $maps | $rw | $wr | $um | $rc | $sn |" >> "$OUT/summary.md"
    grep -E 'close\(0\)' "$st" | head -n 8 > "$OUT/qd-$label.close0"
done

{
    echo
    echo "#### strace close(0) lines (first case that has them)"
    for f in "$OUT"/qd-*.close0; do
        [ -s "$f" ] || continue
        echo "- $(basename "$f" .close0):"
        sed 's/^/    /' "$f"
        break
    done
    echo
    echo "#### daemon log excerpts"
    for f in "$OUT"/qd-*.log; do
        echo "- $(basename "$f" .log): $(grep -E 'fuse|uring|Sanitizer|error' "$f" | grep -v '^FUSE_INIT: [a-z_]*=[0-9]' | head -n 4 | tr '\n' ' ' | head -c 400)"
    done
} >> "$OUT/summary.md"
cat "$OUT/summary.md"
exit 0
