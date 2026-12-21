#!/bin/bash
# Smoke test for libfuse-audit-run.yml: mount example/hello and
# passthrough_hp from the sanitized build, read through them, compile a
# program against the installed fuse3, unmount, and report the transport.
set -e

M=$OUT/mnt
mkdir -p "$M" "$OUT/src"
echo hi > "$OUT/src/f"

"$FUSE_BUILD/example/hello" -f "$M" > "$OUT/hello.log" 2>&1 &
for _ in $(seq 50); do mountpoint -q "$M" && break; sleep 0.1; done
hello=$(cat "$M/hello")
"$FUSE_PREFIX/bin/fusermount3" -u "$M"
wait

FUSE_URING_ENABLE=$IO_URING FUSE_INIT_STATUS=1 \
    "$FUSE_BUILD/example/passthrough_hp" --foreground "$OUT/src" "$M" \
    > "$OUT/passthrough_hp.log" 2>&1 &
for _ in $(seq 50); do mountpoint -q "$M" && break; sleep 0.1; done
pt=$(cat "$M/f")
"$FUSE_PREFIX/bin/fusermount3" -u "$M"
wait

cat > "$OUT/t.c" <<'EOF'
#define FUSE_USE_VERSION 319
#include <fuse.h>
#include <stdio.h>
int main(void) { printf("fuse %d\n", fuse_version()); return 0; }
EOF
cc -fsanitize=address,undefined $(pkg-config --cflags fuse3) "$OUT/t.c" -o "$OUT/t" \
    $(pkg-config --libs fuse3) -Wl,-rpath,"$(pkg-config --variable=libdir fuse3)"
ver=$("$OUT/t")

{
    echo "### smoke"
    echo
    echo "- kernel: $(uname -r), io_uring wanted: $IO_URING"
    echo "- hello: $hello"
    echo "- passthrough_hp: $pt"
    echo "- linked program: $ver"
    echo "- transport line: $(grep -m1 'FUSE_INIT: io_uring=' "$OUT/passthrough_hp.log" || echo none)"
} | tee "$OUT/summary.md"
