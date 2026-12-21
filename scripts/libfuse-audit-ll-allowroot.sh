#!/bin/bash
# -o allow_root: libfuse answers EACCES to every request from a uid that is
# neither the mount owner nor root, except for a list of opcodes that only
# follow an operation which was already allowed (READ, WRITE, FSYNC,
# RELEASE, ...).  FLUSH is sent on every close() of such a file descriptor
# but is not on that list.
#
# The mount owner (the runner user) opens a file on the mount and hands the
# descriptor to a process running as nobody, which writes through it and
# then closes it.  Compared with the same steps on an allow_other mount.
#
# args: none.  Runs tree A, and tree B on an A/B run.
set -u

M=$OUT/mnt
S=$OUT/src
mkdir -p "$M" "$S"

# As nobody: write one line to fd 1, then close fd 1 and report the result.
PY='import os, sys
n = os.write(1, b"written by uid %d\n" % os.getuid())
try:
    os.close(1)
    print("write=%d close=ok" % n, file=sys.stderr)
except OSError as e:
    print("write=%d close=%s" % (n, os.strerror(e.errno)), file=sys.stderr)'

nobody()
{
    sudo -n setpriv --reuid=65534 --regid=65534 --clear-groups -- "$@"
}

one()
{
    local tree=$1 build=$2 prefix=$3 mode=$4 tag pid py cat_rc cat_err content denied flushes
    tag=$tree-${mode%%,*}
    rm -f "$S"/*
    "$build/example/passthrough_ll" -f -d -o "$mode,source=$S" "$M" \
        > "$OUT/$tag-daemon.log" 2>&1 &
    pid=$!
    for _ in $(seq 100); do mountpoint -q "$M" && break; sleep 0.1; done
    if ! mountpoint -q "$M"; then
        echo "| $tree | $mode | mount failed: $(tail -n 2 "$OUT/$tag-daemon.log" | tr '\n' ' ') | | | | |" >> "$OUT/summary.md"
        kill "$pid" 2> /dev/null; wait "$pid" 2> /dev/null
        return
    fi

    nobody python3 -c "$PY" > "$M/py.out" 2> "$OUT/$tag-py.err"
    py=$(tail -n 1 "$OUT/$tag-py.err")

    nobody cat /etc/hostname > "$M/cat.out" 2> "$OUT/$tag-cat.err"
    cat_rc=$?
    cat_err=$(tr '\n' ' ' < "$OUT/$tag-cat.err")

    sync
    content="py.out=[$(tr -d '\n' < "$S/py.out" 2> /dev/null)] cat.out=$(wc -c < "$S/cat.out" 2> /dev/null)B"
    flushes=$(grep -c 'opcode: FLUSH' "$OUT/$tag-daemon.log")
    denied=$(grep -c 'error: -13' "$OUT/$tag-daemon.log")

    "$prefix/bin/fusermount3" -u "$M"
    wait "$pid"
    echo "| $tree | $mode | $py | rc=$cat_rc $cat_err | $content | $flushes | $denied |" >> "$OUT/summary.md"
}

{
    echo "### ll-allowroot: close() of a descriptor handed to another user"
    echo
    echo "kernel $(uname -r), runner uid $(id -u), writer uid 65534 (nobody)"
    echo
    echo "| tree | mount option | python os.close(1) as nobody | cat as nobody | file content in source dir | FLUSH requests | replies with -EACCES |"
    echo "|---|---|---|---|---|---|---|"
} > "$OUT/summary.md"

for mode in allow_root allow_other; do
    one a "$FUSE_BUILD" "$FUSE_PREFIX" "$mode"
    [ -z "${FUSE_BUILD_B:-}" ] || one b "$FUSE_BUILD_B" "$FUSE_PREFIX_B" "$mode"
done
cat "$OUT/summary.md"
exit 0
