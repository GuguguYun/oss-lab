#!/bin/bash
# libarchive explore: LABEL BINDIR OUTDIR [SCENARIO...]
# BINDIR holds bsdtar, bsdcpio, bsdunzip, bsdcat of one build. Runs as root.
# Per scenario: rc/stdout/stderr of each command and manifests of extracted
# trees, plus "<tag>-vs-src.out" = diff of the extracted tree against the
# source tree, so two labels can be compared with ../rsync/compare.py.
set -u
LABEL=$1 BIN=$2 OUT=$3
shift 3
LAB=$(cd "$(dirname "$0")" && pwd)
GEN="python3 $LAB/../rsync/gen.py"
MAN="python3 $LAB/../rsync/manifest.py"
W=/tmp/lx/$LABEL
rm -rf "$W"; mkdir -p "$W" "$OUT"
export LC_ALL=C.UTF-8 TZ=UTC
T=${LX_TIMEOUT:-300}
BT=$BIN/bsdtar BC=$BIN/bsdcpio BU=$BIN/bsdunzip BCAT=$BIN/bsdcat

x() { # x TAG CMD ARGS... (run in $W)
	local tag=$1; shift
	( cd "$W" && timeout "$T" "$@" ) >"$OD/$tag.out" 2>"$OD/$tag.err" <"${XIN:-/dev/null}"
	echo $? >"$OD/$tag.rc"
}
m() { $MAN "$W/$2" "${@:3}" >"$OD/$1.man" 2>&1; }
vs() { # vs TAG DIR [opts]: manifest of DIR and its diff against the source
	m "$1" "$2" "${@:3}"
	$MAN "$W/src" "${@:3}" >"$W/.srcman" 2>&1
	diff "$W/.srcman" "$OD/$1.man" >"$OD/$1-vs-src.out"
}

cached() { # cached KIND ARGS...: generate $W/src once per scenario, later labels copy it
	local c=/tmp/lx-src-cache/$sc
	if [ -d "$c" ]; then cp -a "$c" "$W/src"; return; fi
	$GEN "$1" "$W/src" "${@:2}"
	mkdir -p /tmp/lx-src-cache; cp -a "$W/src" "$c"
}
mksrc() { # cached: the first label generates, later labels copy (same times, owners, xattrs)
	local c=/tmp/lx-src-cache/$sc
	if [ -d "$c" ]; then cp -a "$c" "$W/src"; return; fi
	mksrc_gen
	mkdir -p /tmp/lx-src-cache; cp -a "$W/src" "$c"
}
mksrc_gen() { # rich tree: odd names, hard links, symlinks, sparse, devices, xattrs, ACLs, owners, times
	$GEN tree "$W/src" 400 1
	$GEN hlinks "$W/src/hl" 40 2
	$GEN sparse "$W/src/sp"
	$GEN names "$W/src/nm"
	mknod "$W/src/chr" c 1 3; mknod "$W/src/blk" b 7 200; mkfifo "$W/src/fifo"
	( cd "$W/src" && for f in $(find d00* -maxdepth 1 -type f | head -20); do setfacl -m u:1234:rw "$f"; setfattr -n user.k -v "val-$f" "$f"; done
	  setfattr -n user.empty -v "" d000 2>/dev/null
	  chown 2097152:2097153 d001 2>/dev/null; chown 4000000000:16 d002 2>/dev/null; chown 65534 d003
	  touch -h -d @-1 d004 2>/dev/null; touch -d '1901-12-14 00:00:00' d005 2>/dev/null; touch -d '2242-03-16 12:56:32' d006 2>/dev/null
	  touch -d @8589934592 d007 2>/dev/null; true )
}

sc_formats() {
	mksrc
	for F in ustar pax gnutar v7tar cpio newc odc bin shar zip 7zip xar iso9660 warc mtree; do
		x "c-$F" "$BT" -c --format="$F" -f "a.$F" -C src .
		x "t-$F" "$BT" -tvf "a.$F"
		mkdir -p "x_$F"
		x "x-$F" "$BT" -xp --xattrs --acls --numeric-owner -f "a.$F" -C "x_$F"
		vs "x-$F" "x_$F"
		rm -rf "${W:?}/x_$F"
	done
}
sc_filters() {
	cached tree 300 3
	for z in gzip bzip2 xz lzma zstd lz4 lzip lzop compress grzip lrzip uuencode b64encode; do
		x "c-$z" "$BT" -c --format=pax "--$z" -f "a.$z" -C src .
		x "cat-$z" sh -c "'$BCAT' a.$z | sha256sum"
		mkdir -p "x_$z"; x "x-$z" "$BT" -xpf "a.$z" -C "x_$z"; vs "x-$z" "x_$z"
		rm -rf "${W:?}/x_$z"
	done
	x o1 "$BT" -c --format=pax --zstd --options zstd:compression-level=19,zstd:threads=2 -f a.o1 -C src .
	x o2 "$BT" -c --format=pax --gzip --options gzip:compression-level=1,gzip:timestamp -f a.o2 -C src .
	x o3 "$BT" -c --format=pax --xz --options xz:threads=4 -f a.o3 -C src .
	x o4 "$BT" -c --format=zip --options zip:compression=store,zip:encryption=aes256 --passphrase=pw -f a.o4 -C src .
	x o5 "$BT" -c --format=7zip --options 7zip:compression=lzma2,7zip:compression-level=9 -f a.o5 -C src .
	for i in 1 2 3 4 5; do mkdir -p "xo$i"; x "xo$i" "$BT" -xpf "a.o$i" --passphrase=pw -C "xo$i"; vs "xo$i" "xo$i"; done
}
sc_gnu() { # archives made by GNU tar / cpio / zip / 7z / xorriso, read by this build
	mksrc
	cd "$W" || return
	for g in gnu oldgnu posix ustar v7; do
		tar --format=$g -cf "g-$g.tar" --sparse --xattrs --acls -C src . 2>"$OD/mk-$g.err"
		mkdir -p "x_$g"; x "x-$g" "$BT" -xp --xattrs --acls --numeric-owner -f "g-$g.tar" -C "x_$g"; vs "x-$g" "x_$g"
		x "t-$g" "$BT" -tvf "g-$g.tar"
		rm -rf "x_$g"
	done
	for h in newc crc odc bin ustar tar hpodc hpbin; do
		( cd src && find . -depth -print0 | cpio --null -o -H $h >"../c-$h.cpio" 2>"$OD/mk-cpio-$h.err" )
		mkdir -p "xc_$h"; ( cd "xc_$h" && timeout "$T" "$BC" -idmu --numeric-uid-gid <"../c-$h.cpio" >"$OD/xc-$h.out" 2>"$OD/xc-$h.err"; echo $? >"$OD/xc-$h.rc" )
		vs "xc-$h" "xc_$h"
		x "tc-$h" "$BC" -itv -I "c-$h.cpio"
		rm -rf "xc_$h"
	done
	( cd src && zip -qry ../z.zip . ) ; mkdir -p xz_; x "x-zip" "$BT" -xpf z.zip -C xz_; vs x-zip xz_
	x "u-zip" "$BU" -d xu_ z.zip; vs u-zip xu_
	x "ul-zip" "$BU" -lv z.zip
	( cd src && 7z a -snl -bd ../s.7z . >/dev/null 2>&1 ); mkdir -p x7; x "x-7z" "$BT" -xpf s.7z -C x7; vs x-7z x7
	xorriso -as mkisofs -quiet -R -J -o iso.iso src 2>/dev/null; mkdir -p xi; x "x-iso" "$BT" -xpf iso.iso -C xi; vs x-iso xi
	x "t-iso" "$BT" -tvf iso.iso
}
sc_interop() { # archives made by this build, read by GNU tools
	mksrc
	cd "$W" || return
	for F in ustar pax gnutar; do
		x "c-$F" "$BT" -c --format=$F --xattrs --acls -f "b-$F.tar" -C src .
		mkdir -p "g_$F"; x "g-$F" tar --xattrs --acls --xattrs-include='*' --numeric-owner -xpf "b-$F.tar" -C "g_$F"; vs "g-$F" "g_$F"
		rm -rf "g_$F"
	done
	for F in newc odc bin; do
		x "c-$F" "$BT" -c --format=$F -f "b-$F.cpio" -C src .
		mkdir -p "gc_$F"; ( cd "gc_$F" && timeout "$T" cpio -idmu --numeric-uid-gid <"../b-$F.cpio" >"$OD/gc-$F.out" 2>"$OD/gc-$F.err"; echo $? >"$OD/gc-$F.rc" ); vs "gc-$F" "gc_$F"
		rm -rf "gc_$F"
	done
	x c-zip "$BT" -c --format=zip -f b.zip -C src .
	mkdir -p uz; x uz unzip -q -X b.zip -d uz; vs uz uz
	x c-7z "$BT" -c --format=7zip -f b.7z -C src .
	mkdir -p s7; x s7 7z x -snl -bd -os7 b.7z; vs s7 s7
	x c-iso "$BT" -c --format=iso9660 --options rockridge,joliet -f b.iso -C src .
	x iso-check xorriso -indev b.iso -find / -exec lsdl --
	x c-xar "$BT" -c --format=xar -f b.xar -C src .
}
sc_ops() {
	cached tree 300 4
	cd "$W" || return
	x c "$BT" -cf base.tar -C src .
	cp base.tar app.tar; echo extra >extra.txt
	x r "$BT" -rf app.tar extra.txt; x tr "$BT" -tf app.tar
	cp base.tar upd.tar; touch -d @2000000000 src/f00011
	x u "$BT" -uf upd.tar -C src ./f00011; x tu "$BT" -tvf upd.tar
	x rz "$BT" -rf base.tar.gz extra.txt
	x cz "$BT" -czf base.tgz -C src .; x rz2 "$BT" -rf base.tgz extra.txt
	mkdir -p s1; x s1 "$BT" -xf base.tar -C s1 -s ',^\./d0\([0-9]*\),./renamed\1,' -s ',f000,F000,g'; m s1 s1
	mkdir -p s2; x s2 "$BT" -xf base.tar -C s2 --strip-components=2; m s2 s2
	mkdir -p s3; x s3 "$BT" -xf base.tar -C s3 --exclude='*/f00*' --include='./d00*'; m s3 s3
	mkdir -p k; cp -a src/. k/; echo changed >k/f00012
	x k "$BT" -xkf base.tar -C k; m k k
	x kn "$BT" -xf base.tar -C k --keep-newer-files; m kn k
	x U "$BT" -xUf base.tar -C k; m U k
	x sw "$BT" -xf base.tar -C k --safe-writes; m sw k
	( cd src && find . -type f | head -50 | tr '\n' '\0' >../list0 )
	x T "$BT" -cf t.tar --null -T list0 -C src; x tT "$BT" -tf t.tar
	x n "$BT" -cnf n.tar -C src . ; x tn "$BT" -tf n.tar
	x nm "$BT" -cf nm.tar --newer-mtime='2010-01-01' -C src .; x tnm "$BT" -tf nm.tar
	x repack "$BT" -cf re.tar --format=pax @base.tar; x tre "$BT" -tvf re.tar
	x P "$BT" -cPf abs.tar "$W/src/f00013"; x tP "$BT" -tvf abs.tar
	mkdir -p cp_p; ( cd src && find . -print | timeout "$T" "$BC" -pdm "$W/cp_p" >"$OD/cp_p.out" 2>"$OD/cp_p.err"; echo $? >"$OD/cp_p.rc" ); m cp_p cp_p
	mkdir -p cp_l; ( cd src && find . -print | timeout "$T" "$BC" -pdml "$W/cp_l" >"$OD/cp_l.out" 2>"$OD/cp_l.err"; echo $? >"$OD/cp_l.rc" ); m cp_l cp_l
	x mtree "$BT" -cf - --format=mtree --options='!all,type,mode,uid,gid,size,time,link,sha256' -C src .
	x mtree2 sh -c "'$BT' -cf spec.mtree --format=mtree -C src . && cd src && '$BT' -cf ../frommtree.tar @../spec.mtree && '$BT' -tvf ../frommtree.tar"
}
sc_big() { # >8 GiB sparse member, long names, big ids in every tar/cpio format
	mkdir -p "$W/src"
	truncate -s 9G "$W/src/nine-gig"; printf tail >>"$W/src/nine-gig"
	truncate -s 4294967296 "$W/src/four-gig"
	chown 2097152 "$W/src/four-gig"
	for F in ustar pax gnutar newc odc bin zip; do
		x "c-$F" "$BT" -c -S --format=$F -f "$W/a.$F" -C "$W/src" .
		x "t-$F" "$BT" -tvf "$W/a.$F"
		rm -f "$W/a.$F"
	done
}

sc_cpiolimits() { # header fields that do not fit each cpio format: refused, warned or silently clamped?
	mkdir -p "$W/src"
	cd "$W/src" || return
	for v in 0 262143 262144 2097152 65536 4294967294; do echo "$v" >"uid$v"; chown "$v" "uid$v"; echo "$v" >"gid$v"; chgrp "$v" "gid$v"; done
	echo n >"mt-neg1"; touch -d @-1 mt-neg1; echo n >mt-1901; touch -d '1901-12-14 00:00:00' mt-1901
	echo n >mt-2106; touch -d @4294967296 mt-2106; echo n >mt-2242; touch -d @8589934592 mt-2242; echo n >mt-ok; touch -d @1700000000 mt-ok
	mknod dev-big c 4095 1048575; mknod dev-small c 1 3
	cd "$W" || return
	for F in odc newc bin pwb ustar pax gnutar v7tar; do
		x "c-$F" "$BT" -cvf "a.$F" --format=$F -C src .
		x "t-$F" "$BT" -tvf "a.$F" --numeric-owner
		mkdir -p "x_$F"; x "x-$F" "$BT" -xpf "a.$F" --numeric-owner -C "x_$F"; vs "x-$F" "x_$F"; rm -rf "${W:?}/x_$F"
	done
	for h in odc newc crc bin; do
		( cd src && ls | cpio -o -H $h >"../g.$h" 2>"$OD/gnu-cpio-$h.err"; echo $? >"$OD/gnu-cpio-$h.rc" )
		x "tg-$h" "$BT" -tvf "g.$h" --numeric-owner
	done
}

SCEN=${*:-formats filters gnu interop ops big cpiolimits}
for sc in $SCEN; do
	OD=$OUT/$sc; mkdir -p "$OD"
	rm -rf "${W:?}"/*
	export ASAN_OPTIONS="log_path=$OD/asan:detect_leaks=0:abort_on_error=0:halt_on_error=0"
	export UBSAN_OPTIONS="log_path=$OD/ubsan:print_stacktrace=1:halt_on_error=0"
	start=$(date +%s.%N)
	( cd "$W" && "sc_$sc" ) >"$OD/script.log" 2>&1
	end=$(date +%s.%N)
	unset ASAN_OPTIONS UBSAN_OPTIONS
	echo "$sc $(echo "$end - $start" | bc)" >>"$OUT/times.txt"
done
rm -rf "$W"
