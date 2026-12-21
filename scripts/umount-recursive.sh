#!/bin/bash
# Time "umount -R" of a tmpfs with N bind mounts below it, in a private
# mount namespace. Run as root:
#   umount-recursive.sh [-o <umount options>] [-s <dir>] <label> <bindir> <count>...
# -o replaces the default "-R" (e.g. "-Rl" or "-R --lazy").
# -s runs umount under strace instead of timing it, saves the trace in <dir>
# and prints the number of mountinfo opens.
set -u

here=$(dirname "$(readlink -f "$0")")

inner() {
	local label=$1 bindir=$2 n=$3 opts=$4 tracedir=$5 base total s e rc trace
	base=$(mktemp -d /tmp/ur.XXXXXX)
	mount -t tmpfs tmpfs "$base"
	mkdir "$base/src"
	python3 "$here/mkmounts.py" "$base" "$n" || exit 1
	if [ -n "$tracedir" ]; then
		trace="$tracedir/$label-$n.strace"
		# shellcheck disable=SC2086 # $opts holds several options
		strace -f -qq --seccomp-bpf -e trace=open,openat -o "$trace" \
			"$bindir/umount" $opts "$base"; rc=$?
		printf '| %s | %s | `%s` | %s | %s | %s |\n' "$label" "$n" "$opts" \
			"$(grep -c 'mountinfo"' "$trace")" \
			"$rc" "$(grep -c " $base" /proc/self/mountinfo)"
		gzip -f "$trace"
		return
	fi
	total=$(wc -l < /proc/self/mountinfo)
	s=$(date +%s%N)
	# shellcheck disable=SC2086 # $opts holds several options
	"$bindir/umount" $opts "$base"; rc=$?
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

opts=-R tracedir=
while getopts o:s: flag; do
	case $flag in
	o) opts=$OPTARG ;;
	s) tracedir=$(readlink -f "$OPTARG") ;;
	*) exit 2 ;;
	esac
done
shift $((OPTIND - 1))

label=$1 bindir=$2
shift 2
for n in "$@"; do
	unshare -m --propagation private "$0" --inner "$label" "$bindir" "$n" "$opts" "$tracedir"
done
