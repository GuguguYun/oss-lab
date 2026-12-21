#!/bin/bash
# Build libauparse, ausearch, aureport and aulast from an audit-userspace
# checkout with clang ASan + UBSan (+ libFuzzer coverage), then link the
# libFuzzer targets in this directory against the static libraries.
#
# usage: build.sh SRCDIR OUTDIR
set -euo pipefail
src=$(realpath "$1")
out=$(mkdir -p "$2" && realpath "$2")
here=$(dirname "$(realpath "$0")")

san="-fsanitize=address,undefined -fno-sanitize-recover=undefined"
cflags="-O1 -g -fno-omit-frame-pointer $san -fsanitize=fuzzer-no-link"

cd "$src"
git log -1 --format='source: %H %s (%cd)'
autoreconf -f --install > "$out/autoreconf.log" 2>&1
CC=clang CFLAGS="$cflags" LDFLAGS="$san" ./configure \
	--disable-shared --enable-static --without-python3 --without-golang \
	--without-libcap-ng > "$out/configure.log" 2>&1 ||
	{ tail -50 "$out/configure.log"; exit 1; }
j=$(nproc)
{
	make -j"$j" -C common
	make -j"$j" -C lib
	make -j"$j" -C auparse
	make -j"$j" -C src ausearch aureport
	make -j"$j" -C tools/aulast
} > "$out/make.log" 2>&1 || { tail -80 "$out/make.log"; exit 1; }
cp src/ausearch src/aureport tools/aulast/aulast "$out/"

libs="auparse/.libs/libauparse.a lib/.libs/libaudit.a common/.libs/libaucommon.a"
for t in feed buffer file expr; do
	clang $cflags -fsanitize=fuzzer -I"$src/auparse" -I"$src/lib" -I"$src" \
		"$here/fuzz_$t.c" $libs -o "$out/fuzz_$t"
done
ls -l "$out"
