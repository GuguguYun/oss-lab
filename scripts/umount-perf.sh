#!/bin/bash
# Run "umount -R" of a tmpfs with N bind mounts below it, in a private mount
# namespace, plain or under a profiler. Run as root:
#   umount-perf.sh <time|perf|strace|ltrace> <bindir> <count> <outdir>
# perf mode uses the perf binary in $PERF and writes <outdir>/perf.data.
set -u

here=$(dirname "$(readlink -f "$0")")

inner() {
	local mode=$1 bindir=$2 n=$3 out=$4 base total s e rc
	base=$(mktemp -d /tmp/ur.XXXXXX)
	mount -t tmpfs tmpfs "$base"
	mkdir "$base/src"
	python3 "$here/mkmounts.py" "$base" "$n" || exit 1
	total=$(wc -l < /proc/self/mountinfo)
	case $mode in
	time)	cmd=() ;;
	perf)	cmd=("$PERF" record -q -e cpu-clock -F 1999 -g --call-graph dwarf
		     -o "$out/perf.data" --) ;;
	strace)	cmd=(strace -c -o "$out/strace.txt") ;;
	ltrace)	cmd=(ltrace -c -o "$out/ltrace.txt") ;;
	esac
	s=$(date +%s%N)
	"${cmd[@]}" "$bindir/umount" -R "$base"; rc=$?
	e=$(date +%s%N)
	printf '| %s | %s | %s | %d.%03d | %s | %s |\n' "$mode" "$n" "$total" \
		$(( (e - s) / 1000000000 )) $(( (e - s) / 1000000 % 1000 )) \
		"$rc" "$(grep -c " $base" /proc/self/mountinfo)"
}

if [ "${1:-}" = "--inner" ]; then
	shift
	inner "$@"
	exit
fi

unshare -m --propagation private "$0" --inner "$@"
