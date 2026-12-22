#!/bin/bash
# openzfs/zfs#20259: zfs receive -d/-e of an incremental replication stream
# whose constructed destination name is longer than 255 characters.
# Prints one RESULT line: exit status and first stderr line of each receive.
set -u
W=${W:-/var/tmp/ab}
mkdir -p "$W"
truncate -s 256m "$W/s" "$W/t"
zpool create -f -O mountpoint=none rls "$W/s"
zpool create -f -O mountpoint=none rld "$W/t"
long=$(printf 'a%.0s' $(seq 200))
dest=$(printf 'b%.0s' $(seq 60))
zfs create -p "rls/x/$long"
zfs snapshot -r "rls/x/$long@1"
zfs snapshot -r "rls/x/$long@2"
zfs create "rld/$dest"
zfs send -R -i @1 "rls/x/$long@2" > "$W/inc"
res=""
for opt in -d -e; do
	zfs receive $opt "rld/$dest" < "$W/inc" > "$W/out" 2> "$W/err"
	rc=$?
	echo "== zfs receive $opt: exit $rc"; cat "$W/err"
	res="$res $opt: exit $rc ($(grep -m1 -E 'runtime error|AddressSanitizer|too long|cannot' "$W/err" | sed 's/^.*runtime error: /UBSan: /' | cut -c1-90));"
done
children=$(zfs list -H -r -o name "rld/$dest" | wc -l)
echo "RESULT$res datasets under dest: $((children - 1))"
zpool destroy rls; zpool destroy rld
rm -f "$W/s" "$W/t" "$W/inc"
