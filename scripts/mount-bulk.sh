#!/bin/bash
# Time bulk mount operations: mount -a with N fstab entries (fresh and
# again when all are mounted) and umount -R of a tree with N submounts.
# Run as root: mount-bulk.sh <label> <bindir> <count>...
set -u

here=$(dirname "$(readlink -f "$0")")

# wall time of one run in milliseconds; "fail" if the command failed
ms() {
	local s e
	s=$(date +%s%N)
	timeout 900 "$@" > /dev/null 2>&1 || { echo fail; return; }
	e=$(date +%s%N)
	printf '%d.%03d' $(( (e - s) / 1000000 )) $(( (e - s) / 1000 % 1000 ))
}

inner() {
	local label=$1 bindir=$2 n=$3 base fresh again verify urec tree
	base=$(mktemp -d /tmp/mb.XXXXXX)
	mount -t tmpfs tmpfs "$base"
	mkdir "$base/src" "$base/tree"
	python3 - "$base" "$n" <<'PY'
import os, sys
base, n = sys.argv[1], int(sys.argv[2])
with open(os.path.join(base, "fstab"), "w") as f:
    for i in range(1, n + 1):
        os.mkdir(os.path.join(base, f"f{i}"))
        f.write(f"{base}/src {base}/f{i} none bind 0 0\n")
PY
	fresh=$(ms "$bindir/mount" -a -T "$base/fstab")
	again=$(ms "$bindir/mount" -a -T "$base/fstab")
	verify=$(ms "$bindir/findmnt" --verify --tab-file "$base/fstab")

	# a separate tree with n submounts for umount -R
	mount -t tmpfs tmpfs "$base/tree"
	mkdir "$base/tree/src"
	python3 "$here/mkmounts.py" "$base/tree" "$n" || exit 1
	tree=$(wc -l < /proc/self/mountinfo)
	urec=$(ms "$bindir/umount" -R "$base/tree")

	printf '| %s | %s | %s | %s | %s | %s | %s |\n' \
		"$label" "$n" "$fresh" "$again" "$verify" "$tree" "$urec"
	umount -R "$base"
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
