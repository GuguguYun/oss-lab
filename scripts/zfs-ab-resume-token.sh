#!/bin/bash
# libzfs asks zfs_prop_get() whether a receive_resume_token is set by passing
# a NULL buffer of size 0, which reaches strlcpy(NULL, token, 0).  Run the
# three commands that do that on a dataset left by an interrupted zfs recv -s.
# Prints one RESULT line: exit status and first sanitizer line of each.
set -u
W=${W:-/var/tmp/ab}
mkdir -p "$W/dev"
truncate -s 1g "$W/dev/v"
zpool create -f -O mountpoint="$W/mnt" rtp "$W/dev/v"
zfs create rtp/src
head -c 64m /dev/urandom > "$W/mnt/src/f"
zfs snapshot rtp/src@a
zfs send rtp/src@a > "$W/full"
res=""
run() { # run <label> <cmd...>
	local label=$1; shift
	"$@" > "$W/out" 2> "$W/err"
	local rc=$?
	echo "== $label: exit $rc"; cat "$W/err"
	res="$res $label: exit $rc ($(grep -m1 -E 'runtime error|AddressSanitizer|cannot' "$W/err" | sed 's/^.*runtime error: /UBSan: /' | cut -c1-80));"
}
head -c 30m "$W/full" | zfs recv -s rtp/part
tok=$(zfs get -H -o value receive_resume_token rtp/part)
echo "token: ${tok:0:40}..."
run "zfs mount -a" zfs mount -a
run "export+import" bash -c "zpool export rtp && zpool import -d $W/dev rtp"
run "resume recv" bash -o pipefail -c "zfs send -t $tok | zfs recv -s rtp/part"
cmp "$W/mnt/src/f" "$W/mnt/part/f" && res="$res resumed data matches;"
echo "RESULT$res"
zpool destroy rtp
rm -rf "$W"
