#!/bin/bash
# Link libFuzzer targets around ausearch, aureport and aulast.  Run after
# build.sh on the same tree: it reuses config.h and the static libraries.
# Each tool's own sources are taken from its Makefile.am and compiled into
# the target; the file holding main() is #included by the harness instead.
#
# usage: build-tools.sh SRCDIR OUTDIR
set -euo pipefail
src=$(realpath "$1")
out=$(realpath "$2")
here=$(dirname "$(realpath "$0")")

san="-fsanitize=address,undefined -fno-sanitize-recover=undefined"
cflags="-O1 -g -fno-omit-frame-pointer $san -fsanitize=fuzzer"
inc="-DHAVE_CONFIG_H -D_GNU_SOURCE -I$src -I$src/src -I$src/lib -I$src/auparse -I$src/common -I$src/src/libev -I$src/audisp -I$src/tools/aulast -I$here"
libs="$src/auparse/.libs/libauparse.a $src/lib/.libs/libaudit.a $src/common/.libs/libaucommon.a -lm"

sources() { # tool makefile.am dir main.c
	sed -n "s/^$1_SOURCES *= *//p" "$2" | tr ' \t' '\n\n' |
		grep '\.c$' | grep -vx "$4" | sed "s|^|$3/|"
}

cd "$src"
clang $cflags $inc "$here/fuzz_ausearch.c" \
	$(sources ausearch src/Makefile.am src ausearch.c) $libs \
	-Wno-unused-function -o "$out/fuzz_ausearch"
clang $cflags $inc "$here/fuzz_aureport.c" \
	$(sources aureport src/Makefile.am src aureport.c) $libs \
	-Wno-unused-function -o "$out/fuzz_aureport"
clang $cflags $inc "$here/fuzz_aulast.c" \
	$(sources aulast tools/aulast/Makefile.am tools/aulast aulast.c) $libs \
	-Wno-unused-function -o "$out/fuzz_aulast"
ls -l "$out"/fuzz_au*
