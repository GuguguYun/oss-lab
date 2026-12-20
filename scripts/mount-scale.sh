#!/bin/bash
# Time util-linux mount tools with a growing number of mounts.
# Run as root: mount-scale.sh <label> <bindir> <count>...
set -u

here=$(dirname "$(readlink -f "$0")")

# best wall time of 3 runs in milliseconds
best() {
	local b="" s e t
	for _ in 1 2 3; do
		s=$(date +%s%N)
		"$@" > /dev/null 2>&1
		e=$(date +%s%N)
		t=$(( (e - s) / 1000 ))
		if [ -z "$b" ] || [ "$t" -lt "$b" ]; then b=$t; fi
	done
	printf '%d.%03d' $((b / 1000)) $((b % 1000))
}

# mount --bind and umount of one more mount, best of 3 each
mount_umount() {
	local bindir=$1 src=$2 tgt=$3 bm="" bu="" s e t
	for _ in 1 2 3; do
		s=$(date +%s%N); "$bindir/mount" --bind "$src" "$tgt"; e=$(date +%s%N)
		t=$(( (e - s) / 1000 )); if [ -z "$bm" ] || [ "$t" -lt "$bm" ]; then bm=$t; fi
		s=$(date +%s%N); "$bindir/umount" "$tgt"; e=$(date +%s%N)
		t=$(( (e - s) / 1000 )); if [ -z "$bu" ] || [ "$t" -lt "$bu" ]; then bu=$t; fi
	done
	printf '%d.%03d | %d.%03d' $((bm / 1000)) $((bm % 1000)) $((bu / 1000)) $((bu % 1000))
}

inner() {
	local label=$1 bindir=$2 n=$3 base mid total
	base=$(mktemp -d /tmp/ms.XXXXXX)
	mount -t tmpfs tmpfs "$base"
	mkdir "$base/src" "$base/new"
	python3 "$here/mkmounts.py" "$base" "$n" || exit 1
	mid="$base/m$(( (n + 1) / 2 ))"
	total=$(wc -l < /proc/self/mountinfo)

	printf '| %s | %s | %s | %s | %s | %s | %s | %s | %s |\n' \
		"$label" "$total" \
		"$(best "$bindir/findmnt")" \
		"$(best "$bindir/findmnt" --mountpoint "$mid")" \
		"$(best "$bindir/findmnt" --target "$mid/.")" \
		"$(best "$bindir/mount")" \
		"$(mount_umount "$bindir" "$base/src" "$base/new")" \
		"$(best "$bindir/lsblk")"
}

if [ "${1:-}" = "--inner" ]; then
	shift
	inner "$@"
	exit
fi

label=$1 bindir=$2
shift 2
for n in "$@"; do
	unshare -m --propagation private "$0" --inner "$label" "$bindir" "$n"
done
