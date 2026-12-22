#!/bin/bash
# ab-cpio-bin-fifo.sh BSDTAR: a tree of 200 files with one fifo (and one
# socket) in the middle, archived as bin and pwb. Counts what GNU cpio and
# bsdtar can read back and whether every file's data is intact.
BT=$1
W=$(mktemp -d); mkdir "$W/src"; cd "$W/src" || exit 1
for i in $(seq -w 1 200); do head -c $((RANDOM * 3)) /dev/urandom >"f$i"; done
mkfifo f100.fifo
python3 -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' f150.sock
( find . -type f -exec sha256sum {} + | sort -k2 ) >"$W/src.sum"
[ -n "${HDR:-}" ] && { echo "| side | format | bsdtar rc | bsdtar messages | files GNU cpio lists | GNU cpio says | files bsdtar lists | files intact after GNU cpio -i | archive bytes |"; echo "|---|---|---|---|---|---|---|---|---|"; exit 0; }
for F in bin pwb; do
	"$BT" -cf "$W/a.$F" --format=$F . 2>"$W/err.$F"; rc=$?
	msgs=$(sed 's/^bsdtar: //' "$W/err.$F" | tr '\n' ';' | cut -c1-160)
	n_gnu=$(cpio -it <"$W/a.$F" 2>/dev/null | grep -c 'f[0-9]')
	gnu_err=$(cpio -it <"$W/a.$F" 2>&1 >/dev/null | tail -1 | cut -c1-80)
	n_bt=$("$BT" -tf "$W/a.$F" 2>/dev/null | grep -c 'f[0-9]')
	mkdir "$W/x.$F"; (cd "$W/x.$F" && cpio -idm --quiet <"$W/a.$F" 2>/dev/null)
	intact=$(cd "$W/x.$F" && find . -type f -exec sha256sum {} + | sort -k2 | comm -12 - "$W/src.sum" | wc -l)
	echo "| $SIDE | $F | $rc | ${msgs:-(none)} | $n_gnu / 200 | ${gnu_err:-ok} | $n_bt | $intact / 200 | $(stat -c %s "$W/a.$F") |"
done
rm -rf "$W"
