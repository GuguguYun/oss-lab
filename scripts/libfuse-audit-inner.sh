#!/bin/bash
#
# Build libfuse (one tree, or two for an A/B run) with sanitizers, install it
# with a setuid fusermount3, then run one audit script against it.
#
# Runs straight on the runner, or inside a virtme-ng guest through libfuse's
# own test/ci/vm-run.sh, which appends "--work-dir DIR" to the command line.
# Everything the job keeps goes into $WORK_DIR/run (vm-run.sh copies that
# directory back to the host): logs, artifacts and summary.md.
#
# The audit script gets, in its environment:
#   FUSE_SRC FUSE_BUILD FUSE_PREFIX            tree A
#   FUSE_SRC_B FUSE_BUILD_B FUSE_PREFIX_B      tree B, only on an A/B run
#   OUT        directory to write results to; OUT/summary.md -> job summary
#   IO_URING   1 when fuse io-uring has been enabled in the kernel
#   PKG_CONFIG_PATH  finds tree A's fuse3.pc
#   ASAN_OPTIONS LSAN_OPTIONS UBSAN_OPTIONS
# and its arguments from --args (word-split). --meson-opts adds meson options
# (word-split) to both builds.

set -e

SRC_A=
SRC_B=
SCRIPT=
SANITIZE=address,undefined
IO_URING=0
ARGS=
MESON_OPTS=
WORK_DIR=

while [ $# -gt 0 ]; do
    case $1 in
    --src-a)     SRC_A=$2; shift 2 ;;
    --src-b)     SRC_B=$2; shift 2 ;;
    --script)    SCRIPT=$2; shift 2 ;;
    --sanitize)  SANITIZE=$2; shift 2 ;;
    --io-uring)  IO_URING=1; shift ;;
    --args)      ARGS=$2; shift 2 ;;
    --meson-opts) MESON_OPTS=$2; shift 2 ;;
    --work-dir)  WORK_DIR=$2; shift 2 ;;
    *)           echo "$0: bad argument $1" >&2; exit 2 ;;
    esac
done
[ -n "$SRC_A" ] && [ -n "$SCRIPT" ] && [ -n "$WORK_DIR" ] ||
    { echo "$0: need --src-a, --script and --work-dir" >&2; exit 2; }

umask 0022
mkdir -p "$WORK_DIR"
WORK_DIR=$(readlink -f "$WORK_DIR")
OUT=$WORK_DIR/run
mkdir -p "$OUT"
chmod 0755 "$WORK_DIR" "$OUT"

echo "=== $(uname -a)"
echo "=== nproc $(nproc), $(grep MemTotal /proc/meminfo)"

# build SIDE SRC: build into $WORK_DIR/build-SIDE, install into install-SIDE
build()
{
    local side=$1 src=$2
    local b=$WORK_DIR/build-$side p=$WORK_DIR/install-$side
    local opts=(-Dprefix="$p" -Dbuildtype=debugoptimized)

    rm -rf "$b"
    sudo rm -rf "$p"
    mkdir -p "$b" "$p"
    chmod 0755 "$b" "$p"
    [ "$SANITIZE" = none ] ||
        opts+=(-Db_sanitize="$SANITIZE" -Db_lundef=false)
    # shellcheck disable=SC2206 # space separated on purpose
    [ -z "$MESON_OPTS" ] || opts+=($MESON_OPTS)
    echo "=== build $side: $(git -C "$src" log -1 --format='%h %s' 2>/dev/null)"
    meson setup "${opts[@]}" "$b" "$src" > "$OUT/meson-$side.log" 2>&1 ||
        { tail -n 60 "$OUT/meson-$side.log"; exit 1; }
    ninja -C "$b" > "$OUT/ninja-$side.log" 2>&1 ||
        { tail -n 80 "$OUT/ninja-$side.log"; exit 1; }
    sudo env PATH="$PATH" ninja -C "$b" install > "$OUT/install-$side.log" 2>&1 ||
        { tail -n 40 "$OUT/install-$side.log"; exit 1; }
    # libfuse looks for fusermount3 in its own prefix first.
    sudo chmod 4755 "$p/bin/fusermount3"
    if [ -x "$p/sbin/fuservicemount3" ]; then
        sudo chmod 4755 "$p/sbin/fuservicemount3"
    fi
    sudo mkdir -p "$p/etc"
    echo user_allow_other | sudo tee "$p/etc/fuse.conf" > /dev/null
}

build a "$SRC_A"
export FUSE_SRC=$SRC_A FUSE_BUILD=$WORK_DIR/build-a FUSE_PREFIX=$WORK_DIR/install-a
if [ -n "$SRC_B" ]; then
    build b "$SRC_B"
    export FUSE_SRC_B=$SRC_B FUSE_BUILD_B=$WORK_DIR/build-b FUSE_PREFIX_B=$WORK_DIR/install-b
fi
PKG_CONFIG_PATH=$(dirname "$(find "$FUSE_PREFIX" -name fuse3.pc | head -n 1)")
export PKG_CONFIG_PATH

cp "$SRC_A/test/lsan_suppress.txt" "$WORK_DIR/lsan_suppress.txt"
export LSAN_OPTIONS="suppressions=$WORK_DIR/lsan_suppress.txt"
export ASAN_OPTIONS="detect_leaks=1"
export UBSAN_OPTIONS="halt_on_error=1:print_stacktrace=1"
export OUT IO_URING

if [ "$IO_URING" = 1 ]; then
    sudo modprobe fuse 2> /dev/null || true
    echo Y | sudo tee /sys/module/fuse/parameters/enable_uring > /dev/null ||
        { echo "this kernel has no fuse io-uring support"; exit 1; }
    [ ! -e /proc/sys/kernel/io_uring_disabled ] ||
        sudo sysctl -q -w kernel.io_uring_disabled=0
    echo "=== fuse enable_uring=$(cat /sys/module/fuse/parameters/enable_uring)"
fi

echo "=== run $SCRIPT $ARGS"
rc=0
# shellcheck disable=SC2086 # --args is meant to be word-split
bash "$SCRIPT" $ARGS || rc=$?
echo "=== $SCRIPT exited $rc"
# Root-owned files would break the artifact upload.
sudo chown -R "$(id -u):$(id -g)" "$OUT" 2> /dev/null || true
exit $rc
