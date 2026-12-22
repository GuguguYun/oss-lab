#!/bin/bash
# ab-cpio-range.sh BSDTAR: files whose uid, gid, mtime or device number do not
# fit the odc / newc header. Prints one table row per (format, file): what
# bsdtar said, and what GNU cpio and bsdtar read back from the archive.
BT=$1
W=$(mktemp -d); mkdir "$W/src"; cd "$W/src" || exit 1
echo a >uid2097152; chown 2097152 uid2097152
echo b >gid300000; chgrp 300000 gid300000
echo c >mtime1960; touch -d '1960-01-01 00:00:00 UTC' mtime1960
echo d >mtime2200; touch -d '2200-01-01 00:00:00 UTC' mtime2200
mknod dev4095_1048575 c 4095 1048575
echo e >ok; touch -d '2020-01-01 00:00:00 UTC' ok
src() { stat -c '%u %g %Y %t:%T' "$1"; }
[ -n "${HDR:-}" ] && { echo "| side | format | file | source uid gid mtime rdev | bsdtar message | GNU cpio reads back | | bsdtar rc |"; echo "|---|---|---|---|---|---|---|---|"; exit 0; }
for F in odc newc; do
	"$BT" -cf "$W/a.$F" --format=$F . 2>"$W/err.$F"; rc=$?
	mkdir "$W/x.$F"; (cd "$W/x.$F" && cpio -idm --quiet --no-absolute-filenames <"$W/a.$F" 2>/dev/null)
	for f in uid2097152 gid300000 mtime1960 mtime2200 dev4095_1048575 ok; do
		msg=$(grep -F "$f" "$W/err.$F" | sed 's/^bsdtar: //; s/|/\//g' | head -1)
		if [ -e "$W/x.$F/$f" ]; then got=$(src "$W/x.$F/$f"); else got="(not in archive)"; fi
		ok=$([ "$got" = "$(src "$f")" ] && echo same || echo DIFFERENT)
		echo "| $SIDE | $F | $f | $(src "$f") | ${msg:-(no message)} | $got | $ok | $rc |"
	done
done
rm -rf "$W"
