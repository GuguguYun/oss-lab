#!/bin/bash
# Build audit-userspace from a source tree into a self-contained prefix.
# usage: daemon-build.sh <srcdir> <variant: rel|asan> <prefix> <stagedir>
# The result is <stagedir><prefix>; extract it to / on the test machine.
set -euo pipefail
src=$1 variant=$2 prefix=$3 stage=$4

case $variant in
rel)
	cflags="-O2 -g"
	ldflags=""
	;;
asan)
	cflags="-O1 -g -fno-omit-frame-pointer -fsanitize=address,undefined -fno-sanitize-recover=undefined"
	ldflags="-fsanitize=address,undefined"
	;;
*)
	echo "unknown variant $variant" >&2
	exit 1
	;;
esac

b=$(mktemp -d)
cp -a "$src/." "$b/"
cd "$b"
autoreconf -f --install > autoreconf.log 2>&1
CC=gcc CFLAGS="$cflags" LDFLAGS="$ldflags" ./configure --prefix="$prefix" \
	--with-libcap-ng=yes --without-python3 --without-golang \
	--enable-experimental --disable-static > configure.log 2>&1 ||
	{ tail -50 configure.log; exit 1; }
make -j"$(nproc)" > make.log 2>&1 || { tail -80 make.log; exit 1; }
make install DESTDIR="$stage" > install.log 2>&1 || { tail -50 install.log; exit 1; }
ls "$stage$prefix/sbin"
