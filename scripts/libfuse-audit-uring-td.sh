#!/bin/bash
# fuse io-uring teardown while I/O is in flight.
#
# passthrough_hp --nopassthrough over io-uring, 16 writers (some O_DIRECT),
# 8 readers and 4 metadata loops on the mount; after ~1.5 s one of:
#   lazy   fusermount3 -u -z
#   abort  echo 1 > /sys/fs/fuse/connections/N/abort
#   term   SIGTERM to the daemon (fuse_session_exit -> ring drain)
#   int    SIGINT to the daemon
# Then: daemon exit time (30 s limit, kernel stacks if it hangs), exit code,
# sanitizer / ring error lines in its log, load processes left in D state.
#
# args: [rounds] [combo ...]  combo = bp<0|1>-qd<N>-<trigger>[-single]
#       default: 5 rounds of bp{0,1} x qd{1,8} x {lazy,abort,term,int}
set -u

ROUNDS=${1:-5}
shift || true
COMBOS=("$@")
if [ ${#COMBOS[@]} -eq 0 ]; then
    for bp in 0 1; do for qd in 1 8; do for t in lazy abort term int; do
        COMBOS+=("bp$bp-qd$qd-$t")
    done; done; done
fi

M=$OUT/mnt
SRC=$OUT/src
mkdir -p "$M" "$SRC"
FM=$FUSE_PREFIX/bin/fusermount3
mountpoint -q /sys/fs/fuse/connections ||
    sudo mount -t fusectl none /sys/fs/fuse/connections
head -c 64M /dev/urandom > "$SRC/rd"

wait_mount() {
    for _ in $(seq 100); do mountpoint -q "$M" && return 0; sleep 0.1; done
    return 1
}

load() {
    local i
    LP=()
    for i in $(seq 16); do
        if [ $((i % 4)) = 0 ]; then
            dd if=/dev/zero of="$M/w$i" bs=1M count=64 oflag=direct status=none 2> /dev/null &
            LP+=($!)
        else
            dd if=/dev/zero of="$M/w$i" bs=1M count=64 status=none 2> /dev/null &
            LP+=($!)
        fi
    done
    for i in $(seq 8); do
        (for _ in 1 2 3; do cat "$M/rd" > /dev/null 2>&1 || exit; done) &
        LP+=($!)
    done
    for i in $(seq 4); do
        (j=0; while [ $j -lt 2000 ]; do
            : > "$M/m$i-$j" 2> /dev/null || exit
            mv "$M/m$i-$j" "$M/n$i-$j" 2> /dev/null || exit
            stat "$M/n$i-$j" > /dev/null 2>&1 || exit
            rm -f "$M/n$i-$j" 2> /dev/null || exit
            j=$((j + 1))
        done) &
        LP+=($!)
    done
}

{
echo "### io-uring teardown with I/O in flight"
echo
echo "kernel $(uname -r), nproc $(nproc); $ROUNDS rounds per combo"
echo
echo "| combo | rounds | io_uring | exits (s, max) | hung | rc values | san/ring error rounds | D-state after 10 s |"
echo "|---|---|---|---|---|---|---|---|"
} > "$OUT/summary.md"

bad=0
for combo in "${COMBOS[@]}"; do
    bp=${combo#bp}; bp=${bp%%-*}
    qd=${combo#*-qd}; qd=${qd%%-*}
    trig=$(echo "$combo" | cut -d- -f3)
    extra=()
    case $combo in *-single) extra=(--single) ;; esac
    maxt=0; hung=0; rcs=""; errs=""; dst=0; tr=""
    for r in $(seq "$ROUNDS"); do
        rm -rf "${SRC:?}"/w* "$SRC"/m* "$SRC"/n*
        log=$OUT/td-$combo-$r.log
        FUSE_URING_ENABLE=1 FUSE_URING_BUFPOOL=$bp FUSE_URING_QUEUE_DEPTH=$qd \
            FUSE_INIT_STATUS=1 "$FUSE_BUILD/example/passthrough_hp" --foreground \
            --nopassthrough --nocache "${extra[@]}" "$SRC" "$M" > "$log" 2>&1 &
        pid=$!
        if ! wait_mount; then
            rcs="$rcs nomount"; kill -9 $pid 2> /dev/null; wait $pid 2> /dev/null; continue
        fi
        [ -n "$tr" ] || tr=$(grep -m1 -o 'io_uring=[^ ]*' "$log")
        dev=$(mountpoint -d "$M" | cut -d: -f2)
        load
        sleep 1.5
        t0=$(date +%s.%N)
        case $trig in
        lazy)  "$FM" -u -z "$M" ;;
        abort) echo 1 | sudo tee "/sys/fs/fuse/connections/$dev/abort" > /dev/null ;;
        term)  kill -TERM $pid ;;
        int)   kill -INT $pid ;;
        esac
        for _ in $(seq 300); do kill -0 $pid 2> /dev/null || break; sleep 0.1; done
        if kill -0 $pid 2> /dev/null; then
            hung=$((hung + 1))
            {
                echo "=== HUNG $combo round $r"
                for t in /proc/$pid/task/*; do
                    echo "--- $t $(cat "$t/comm" 2> /dev/null)"
                    sudo cat "$t/stack" 2> /dev/null
                done
                command -v gdb > /dev/null &&
                    sudo gdb -batch -p $pid -ex 'thread apply all bt' 2> /dev/null | tail -n 200
            } > "$OUT/td-$combo-$r.hung"
            kill -9 $pid
        fi
        wait $pid; rc=$?
        el=$(awk -v a="$t0" -v b="$(date +%s.%N)" 'BEGIN { printf "%.1f", b - a }')
        maxt=$(awk -v a="$maxt" -v b="$el" 'BEGIN { print (b > a) ? b : a }')
        rcs="$rcs $rc"
        mountpoint -q "$M" && { "$FM" -u -z "$M" 2> /dev/null || sudo umount -l "$M"; }
        sleep 10
        d=$(ps -eo stat,comm | awk '$1 ~ /^D/ && ($2 == "dd" || $2 == "cat" || $2 == "mv" || $2 == "stat" || $2 == "rm")' | wc -l)
        [ "$d" = 0 ] || { dst=$((dst + 1)); ps -eo pid,stat,wchan:32,comm | awk '$2 ~ /^D/' > "$OUT/td-$combo-$r.dstate"; }
        kill -9 "${LP[@]}" 2> /dev/null; pkill -9 -x dd; pkill -9 -x cat
        wait 2> /dev/null
        rm -rf "${M:?}"/* 2> /dev/null
        if grep -q -E 'ERROR: AddressSanitizer|runtime error:|LeakSanitizer|released before teardown|freed twice|failed to submit|Failed to get a ring SQE|invalid commit_id|out of range bufpool' "$log"; then
            errs="$errs $r"
            bad=1
        else
            rm -f "$log"
        fi
    done
    echo "| $combo | $ROUNDS | $tr | $maxt | $hung | $rcs | ${errs:-none} | $dst |" >> "$OUT/summary.md"
    [ "$hung" = 0 ] || bad=1
done

{
    echo
    echo "#### error excerpts"
    for f in "$OUT"/td-*.log; do
        [ -f "$f" ] || continue
        echo "- $(basename "$f"):"
        grep -m6 -E 'ERROR: AddressSanitizer|runtime error:|LeakSanitizer|released before|freed twice|failed to submit|Failed to get|invalid commit_id|out of range|^    #[0-9]' "$f" | sed 's/^/    /'
    done
    for f in "$OUT"/td-*.hung; do
        [ -f "$f" ] || continue
        echo "- $(basename "$f"): $(grep -c . "$f") lines"
        head -n 40 "$f" | sed 's/^/    /'
    done
} >> "$OUT/summary.md"
cat "$OUT/summary.md"
exit $bad
