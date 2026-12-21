#!/bin/bash
# libfuse #1686 through the kernel: example/passthrough (high-level) and the
# python script from the issue, ROUNDS times, each up to SECONDS.
# A hung mount is aborted through /sys/fs/fuse/connections/N/abort.
# args: [ROUNDS] [SECONDS]   default 3 60
set -u
rounds=${1:-3}
secs=${2:-60}
here=$(cd "$(dirname "$0")" && pwd)
M=$OUT/mnt
L=$OUT/lower
S=$OUT/summary.md
mkdir -p "$M"
echo "### #1686 rename(f, f) via the kernel ($(uname -r), $(git -C "$FUSE_SRC" log -1 --format=%h))" > "$S"
echo >> "$S"
hangs=0
for r in $(seq "$rounds"); do
    rm -rf "$L"; mkdir -p "$L"
    "$FUSE_BUILD/example/passthrough" -f "$M" > "$OUT/passthrough-$r.log" 2>&1 &
    pid=$!
    for _ in $(seq 100); do mountpoint -q "$M" && break; sleep 0.1; done
    dev=$(mountpoint -d "$M")
    res=$(timeout $((secs + 30)) python3 "$here/libfuse-audit-hl-1686.py" "$L" "$M$L" "$secs")
    rc=$?
    echo "- round $r: exit $rc: $res" | tee -a "$S"
    if [ "$rc" != 0 ]; then
        hangs=$((hangs + 1))
        # stack of the stuck daemon threads, then abort the connection
        sudo gdb -p "$pid" -batch -ex 'thread apply all bt 8' > "$OUT/gdb-$r.log" 2>&1 || true
        grep -E -m3 'wait_path|get_path2|fuse_lib_rename' "$OUT/gdb-$r.log" | sed 's/^/    /' >> "$S"
        echo 1 | sudo tee "/sys/fs/fuse/connections/${dev#*:}/abort" > /dev/null 2>&1 ||
            for c in /sys/fs/fuse/connections/*/abort; do echo 1 | sudo tee "$c" > /dev/null; done
    fi
    "$FUSE_PREFIX/bin/fusermount3" -u -z "$M" 2> /dev/null
    kill "$pid" 2> /dev/null
    wait "$pid" 2> /dev/null
done
echo >> "$S"
echo "hangs: $hangs / $rounds" | tee -a "$S"
exit 0
