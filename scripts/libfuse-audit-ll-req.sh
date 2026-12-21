#!/bin/bash
# Run libfuse-audit-ll-req.c once per case against tree A (and tree B on an
# A/B run): each case is one hand-built request fed to a low-level session.
# Records whether ASan/UBSan/LSan fired and the first frames of the report.
#
# args: list of CASE or CASE:N (default: all cases below)
set -u

here=$(dirname "$0")
cases=${*:-"ok hdr-short getattr-short symlink-nonul forget-direct forget-loop write-size setxattr-size ioctl-insize notify-unmatched retrieve-short interrupt-flood:1000 interrupt-flood:10000 interrupt-flood:40000"}

build()
{
    local side=$1 src=$2 prefix=$3 pc
    pc=$(dirname "$(find "$prefix" -name fuse3.pc | head -n 1)")
    PKG_CONFIG_PATH=$pc cc -g -O1 -fsanitize=address,undefined -fno-omit-frame-pointer \
        $(PKG_CONFIG_PATH=$pc pkg-config --cflags fuse3) -I"$src/include" \
        "$here/libfuse-audit-ll-req.c" -o "$OUT/ll-req-$side" \
        $(PKG_CONFIG_PATH=$pc pkg-config --libs fuse3) -lpthread \
        -Wl,-rpath,"$(PKG_CONFIG_PATH=$pc pkg-config --variable=libdir fuse3)"
}

run_side()
{
    local side=$1 c n log rc first
    for spec in $cases; do
        c=${spec%%:*}
        n=
        [ "$spec" != "$c" ] && n=${spec#*:}
        log=$OUT/$side-$c${n:+-$n}.log
        $timer "$OUT/ll-req-$side" "$c" $n > "$log" 2>&1
        rc=$?
        first=$(grep -m1 -E 'ERROR: (Address|Leak)Sanitizer|runtime error' "$log" || true)
        frames=$(grep -E '^ +#[0-9]+ ' "$log" | head -n 4 | sed -E 's/^ +#[0-9]+ 0x[0-9a-f]+ in //' | tr '\n' ';' || true)
        extra=$(grep -m1 -E 'interrupt-flood n=|maxrss_kb' "$log" | tr '\n' ' ' || true)
        echo "| $side | $spec | $rc | ${first:-none} | ${frames:-} | ${extra:-} |" >> "$OUT/summary.md"
    done
}

{
    echo "### ll-req: hand-built requests through fuse_session_process_buf"
    echo
    echo "kernel $(uname -r)"
    echo
    echo "| tree | case | exit | first sanitizer line | top frames | notes |"
    echo "|---|---|---|---|---|---|"
} > "$OUT/summary.md"

timer=
[ -x /usr/bin/time ] && timer="/usr/bin/time -f maxrss_kb=%M_wall=%e"
build a "$FUSE_SRC" "$FUSE_PREFIX"
run_side a
if [ -n "${FUSE_SRC_B:-}" ]; then
    build b "$FUSE_SRC_B" "$FUSE_PREFIX_B"
    run_side b
fi
cat "$OUT/summary.md"
exit 0
