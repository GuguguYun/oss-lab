#!/bin/bash
# Time "umount -R" of a tmpfs with N bind mounts below it, in a private
# mount namespace. Run as root: umount-recursive.sh <label> <bindir> <count>...
set -u

here=$(dirname "$(readlink -f "$0")")

inner() {
	local label=$1 bindir=$2 n=$3 base total s e rc
	base=$(mktemp -d /tmp/ur.XXXXXX)
	mount -t tmpfs tmpfs "$base"
	mkdir "$base/src"
	python3 "$here/mkmounts.py" "$base" "$n" || exit 1
	total=$(wc -l < /proc/self/mountinfo)
	s=$(date +%s%N)
	"$bindir/umount" -R "$base"; rc=$?
	e=$(date +%s%N)
	printf '| %s | %s | %s | %d.%03d | %s | %s |\n' "$label" "$n" "$total" \
		$(( (e - s) / 1000000000 )) $(( (e - s) / 1000000 % 1000 )) \
		"$rc" "$(grep -c " $base" /proc/self/mountinfo)"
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
