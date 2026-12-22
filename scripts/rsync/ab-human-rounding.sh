#!/bin/bash
# ab-human-rounding.sh RSYNC: sizes just below a decimal or unit boundary,
# shown by rsync --list-only -h / -hh and --stats -h. Prints one row per size.
[ -n "${HDR:-}" ] && { echo "| side | bytes | --list-only -h | --list-only -hh | --stats -h total | --stats -hh total |"; echo "|---|---|---|---|---|---|"; exit 0; }
RS=$1
W=$(mktemp -d)
for size in 9994 9995 9999 10000 99949 99950 99999 100000 999499 999500 999999 1000000 10230 10235 102399 1048063 1048064 1048575 1048576 1072693248 1073741823; do
	mkdir -p "$W/s$size"; truncate -s "$size" "$W/s$size/f"
	lh=$("$RS" --list-only -h "$W/s$size/f" | awk '{print $2}')
	lhh=$("$RS" --list-only -hh "$W/s$size/f" | awk '{print $2}')
	st=$("$RS" -a -n -h --stats "$W/s$size/" "$W/d$size/" | sed -n 's/^Total file size: \(.*\) bytes$/\1/p')
	sthh=$("$RS" -a -n -hh --stats "$W/s$size/" "$W/d$size/" | sed -n 's/^Total file size: \(.*\) bytes$/\1/p')
	echo "| $SIDE | $size | $lh | $lhh | $st | $sthh |"
done
rm -rf "$W"
