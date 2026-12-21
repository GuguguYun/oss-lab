#!/bin/bash
# Find where mkfs.btrfs --rootdir got slower: build mkfs.btrfs at given commits
# with one fixed CFLAGS and time it on the same source tree.
#
# usage: btrfs-mkfs-bisect.sh timeline <repo dir> <src tree> <ref>...
#        btrfs-mkfs-bisect.sh bisect <repo dir> <src tree> <good ref> <bad ref> [pathspec...]
#
# env: W (scratch dir, tmpfs), LOG (one "<commit> <seconds> <subject>" line per timed commit),
#      REPS (runs per commit, best one counts; default 3)
set -u
self=$(readlink -f "$0")
W=${W:-/mnt/w}
LOG=${LOG:-$PWD/bisect-times.txt}
REPS=${REPS:-3}
CFLAGS_FIXED="-g -O2 -Wall -D_FORTIFY_SOURCE=2"
export W LOG REPS

# build mkfs.btrfs at HEAD of the current directory; nonzero when it does not build
build() {
	git clean -fdxq
	{ ./autogen.sh && ./configure --disable-documentation --disable-python CFLAGS="$CFLAGS_FIXED" &&
		make -j "$(nproc)" mkfs.btrfs; } > "$W/build.log" 2>&1
}

# best of $REPS runs of mkfs --rootdir on $1, in seconds
timeit() {
	local best="" s
	for ((r = 0; r < REPS; r++)); do
		rm -f "$W/img"; truncate -s 24G "$W/img"
		/usr/bin/time -f %e -o "$W/time" ./mkfs.btrfs -f --rootdir "$1" "$W/img" > /dev/null 2> "$W/mkfs.err" || return 1
		s=$(tail -n 1 "$W/time")
		if [ -z "$best" ] || awk "BEGIN{exit !($s < $best)}"; then best=$s; fi
	done
	rm -f "$W/img"
	echo "$best"
}

# time HEAD and log it; prints the seconds, empty when it does not build or run
measure() {
	local src=$1 s
	if ! build; then
		echo "$(git rev-parse --short=12 HEAD) build-failed $(git log -1 --format=%s)" >> "$LOG"
		return 1
	fi
	if ! s=$(timeit "$src"); then
		echo "$(git rev-parse --short=12 HEAD) mkfs-failed $(git log -1 --format=%s)" >> "$LOG"
		return 1
	fi
	echo "$(git rev-parse --short=12 HEAD) $s $(git log -1 --format='%cs %s')" >> "$LOG"
	echo "$s"
}

mode=$1; shift
case $mode in
timeline)
	repo=$1 src=$2; shift 2
	cd "$repo" || exit 1
	for ref in "$@"; do
		git checkout -q --detach "$ref" || continue
		s=$(measure "$src") || s=failed
		echo "| $ref | $(git rev-parse --short=12 HEAD) | $s |"
	done ;;
bisect)
	repo=$1 src=$2 good=$3 bad=$4; shift 4
	cd "$repo" || exit 1
	git checkout -q --detach "$good" && tg=$(measure "$src") || { echo "good $good does not build/run"; exit 1; }
	git checkout -q --detach "$bad" && tb=$(measure "$src") || { echo "bad $bad does not build/run"; exit 1; }
	echo "good $good: ${tg}s, bad $bad: ${tb}s"
	if awk "BEGIN{exit !($tb < $tg * 1.25)}"; then
		echo "less than 25% apart with the same CFLAGS, nothing to bisect"
		exit 0
	fi
	THRESH=$(awk "BEGIN{print ($tg + $tb) / 2}")
	echo "threshold ${THRESH}s"
	export THRESH SRC=$src
	git bisect start "$bad" "$good" -- "$@"
	git bisect run "$self" step
	git bisect log
	git bisect reset -q ;;
step)
	# git bisect run hook: 125 = skip, 0 = good (fast), 1 = bad (slow)
	s=$(measure "$SRC") || exit 125
	awk "BEGIN{exit !($s < $THRESH)}" && exit 0
	exit 1 ;;
*)
	echo "unknown mode $mode" >&2; exit 2 ;;
esac
