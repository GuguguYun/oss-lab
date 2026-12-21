#!/bin/bash
# Replies over fuse io-uring when max_write is not a multiple of the page
# size. The kernel sizes READ and READDIR requests in pages (max_pages =
# ceil(max_write / page)), so with max_write=10000 it asks for 12288 bytes.
# Compare /dev/fuse against io-uring (with and without bufpool) for buffered
# and direct reads of a 1 MiB file, a 3000-entry readdir and a 6000-byte
# xattr, with each READ reply path (fuse_reply_buf / fuse_reply_data from
# memory / from an fd). Also runs example/passthrough_hp --nopassthrough.
#
# args: [max_write ...]   (default: 10000 65536)
set -u

MWS=${*:-10000 65536}
D=$(dirname "$0")
M=$OUT/mnt
mkdir -p "$M"
FM=$FUSE_PREFIX/bin/fusermount3

cc -g -O1 -fsanitize=address,undefined $(pkg-config --cflags fuse3) \
    "$D/libfuse-audit-uring-mw.c" -o "$OUT/mw" \
    $(pkg-config --libs fuse3) -Wl,-rpath,"$(pkg-config --variable=libdir fuse3)" ||
    exit 1
"$OUT/mw" --dump "$OUT/big.expected" || exit 1

wait_mount() {
    for _ in $(seq 100); do mountpoint -q "$M" && return 0; sleep 0.1; done
    return 1
}

# stop PID: unmount and wait up to 30 s for the daemon
stop() {
    local pid=$1
    "$FM" -u "$M" 2> /dev/null || "$FM" -u -z "$M" 2> /dev/null
    for _ in $(seq 300); do kill -0 "$pid" 2> /dev/null || break; sleep 0.1; done
    if kill -0 "$pid" 2> /dev/null; then
        kill -9 "$pid"; echo hung
    fi
    wait "$pid" 2> /dev/null
    echo "rc=$?"
}

# check_reads LOG -> fields: buffered direct readdir xattr
check_reads() {
    local b d r x
    if cat "$M/big" > "$OUT/got" 2> /dev/null && cmp -s "$OUT/got" "$OUT/big.expected"; then
        b=ok
    else
        b="BAD($(stat -c %s "$OUT/got" 2> /dev/null)B,$(cmp "$OUT/got" "$OUT/big.expected" 2>&1 | head -c 60))"
    fi
    if dd if="$M/big" of="$OUT/got" bs=1M iflag=direct status=none 2> "$OUT/dd.err" &&
       cmp -s "$OUT/got" "$OUT/big.expected"; then
        d=ok
    else
        d="BAD($(stat -c %s "$OUT/got" 2> /dev/null)B,$(head -c 60 "$OUT/dd.err"))"
    fi
    r=$(ls -f "$M/dir" 2> "$OUT/ls.err" | wc -l)
    [ -s "$OUT/ls.err" ] && r="$r($(head -c 60 "$OUT/ls.err"))"
    x=$(python3 -c 'import os,sys
try: print(len(os.getxattr(sys.argv[1], "user.big")))
except OSError as e: print("ERR:"+e.strerror)' "$M/big" 2>&1)
    echo "$b | $d | $r | $x"
}

transport() {
    local log=$1
    grep -m1 -o 'FUSE_INIT: io_uring=[^ ]*' "$log" | sed 's/FUSE_INIT: //'
    grep -m1 -o 'io_uring_bufpool=off[^ ]*' "$log"
}

san() {
    grep -E -c 'ERROR: AddressSanitizer|runtime error:|LeakSanitizer|exceeds buffer size' "$1"
}

{
echo "### io-uring replies with max_write not page aligned"
echo
echo "kernel $(uname -r); expected: 1 MiB file, readdir 3002 entries (+ . ..), xattr 6000"
echo
echo "| max_write | transport | READ reply | buffered read | O_DIRECT read | ls entries | xattr len | requests > max_write | daemon | san/err lines |"
echo "|---|---|---|---|---|---|---|---|---|---|"
} > "$OUT/summary.md"

fail=0
for mw in $MWS; do
    for t in dev uring bufpool; do
        case $t in
        dev)     env=(FUSE_URING_ENABLE=0) ;;
        uring)   env=(FUSE_URING_ENABLE=1) ;;
        bufpool) env=(FUSE_URING_ENABLE=1 FUSE_URING_BUFPOOL=1) ;;
        esac
        for mode in buf data fd; do
            log=$OUT/mw-$mw-$t-$mode.log
            env "${env[@]}" FUSE_INIT_STATUS=1 MW_MAX_WRITE=$mw MW_MODE=$mode \
                "$OUT/mw" -f "$M" > "$log" 2>&1 &
            pid=$!
            if ! wait_mount; then
                echo "| $mw | $t | $mode | mount failed | | | | | $(stop $pid) | |" >> "$OUT/summary.md"
                fail=1; continue
            fi
            res=$(check_reads)
            st=$(stop $pid | tr '\n' ' ')
            over=$(grep -o 'reads_over_max_write=[0-9]* max_read_req=[0-9]*.*readdirs_over_max_write=[0-9]* max_readdir_req=[0-9]* reply_failures=[0-9]*' "$log" |
                   sed 's/reads_over_max_write=/rd>/; s/max_read_req=/max /; s/readdirs=[0-9]* //; s/readdirs_over_max_write=/dir>/; s/max_readdir_req=/max /; s/reply_failures=/fail /')
            echo "| $mw | $t $(transport "$log" | tr '\n' ' ') | $mode | $res | $over | $st | $(san "$log") |" >> "$OUT/summary.md"
        done
    done

    # the example daemon, reads through its io-uring payload path
    for t in dev uring bufpool; do
        case $t in
        dev)     env=(FUSE_URING_ENABLE=0) ;;
        uring)   env=(FUSE_URING_ENABLE=1) ;;
        bufpool) env=(FUSE_URING_ENABLE=1 FUSE_URING_BUFPOOL=1) ;;
        esac
        src=$OUT/src
        rm -rf "$src"; mkdir -p "$src/dir"
        cp "$OUT/big.expected" "$src/big"
        (cd "$src/dir" && for i in $(seq 0 2999); do : > "entry-$(printf %08u "$i")-padding-padding-padding-padding"; done)
        python3 -c 'import os,sys; os.setxattr(sys.argv[1], "user.big", b"x"*6000)' "$src/big" 2> /dev/null
        log=$OUT/hp-$mw-$t.log
        env "${env[@]}" FUSE_INIT_STATUS=1 "$FUSE_BUILD/example/passthrough_hp" \
            --foreground --nopassthrough --nocache --max-write=$mw "$src" "$M" > "$log" 2>&1 &
        pid=$!
        if ! wait_mount; then
            echo "| $mw | $t | passthrough_hp | mount failed | | | | | $(stop $pid) | |" >> "$OUT/summary.md"
            fail=1; continue
        fi
        res=$(check_reads)
        st=$(stop $pid | tr '\n' ' ')
        echo "| $mw | $t $(transport "$log" | tr '\n' ' ') | passthrough_hp | $res | - | $st | $(san "$log") |" >> "$OUT/summary.md"
        { echo "- hp-$mw-$t:"; grep -m3 -E 'Assertion|exceeds|AddressSanitizer|runtime error' "$log" | sed 's/^/    /'; } >> "$OUT/notes.md"
    done
done

{ echo; echo "#### passthrough_hp log excerpts"; cat "$OUT/notes.md" 2> /dev/null; } >> "$OUT/summary.md"
for f in "$OUT"/mw-*.log; do
    if grep -q -E 'exceeds|AddressSanitizer|runtime error' "$f"; then
        { echo "- $(basename "$f"):"; grep -m3 -E 'exceeds|AddressSanitizer|runtime error' "$f" | sed 's/^/    /'; } >> "$OUT/summary.md"
    fi
done
cat "$OUT/summary.md"
exit 0
