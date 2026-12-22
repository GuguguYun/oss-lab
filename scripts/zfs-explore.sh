#!/bin/bash
# OpenZFS userspace exploration: run the CLI tools (built with ASan+UBSan,
# kernel module from the same tree loaded) on file-backed pools at scale and
# on edge cases; one table row per command, flagged rows first in the summary.
#
# usage: zfs-explore.sh <group> [scale]
#   groups: datasets snapshots names vdevs import send zdb args tools
# env: W (scratch dir), LOGDIR (kept stderr/stdout of flagged commands),
#      LIMIT (seconds per command)
set -u
group=$1
SCALE=${2:-1}
W=${W:-/mnt/w}
LOGDIR=${LOGDIR:-$PWD/logs}
LIMIT=${LIMIT:-900}
mkdir -p "$W" "$LOGDIR"
export W
ROWS=$LOGDIR/rows.md
FLAGS=$LOGDIR/flagged.md
: > "$ROWS"; : > "$FLAGS"
n=0
# detect_odr_violation=1 as in ZTS (tests/zfs-tests/include/default.cfg.in):
# zstream links libzfs and libzpool, which both carry module/zcommon
export ASAN_OPTIONS=${ASAN_OPTIONS:-detect_leaks=0:abort_on_error=1:disable_coredump=1:detect_odr_violation=1}
export UBSAN_OPTIONS=${UBSAN_OPTIONS:-print_stacktrace=1}
SANRE='AddressSanitizer|LeakSanitizer|runtime error:|UndefinedBehaviorSanitizer|Assertion|ASSERT|VERIFY|panic|stack smashing|double free|corrupted|Segmentation|internal error|Aborted'

row() { printf '| %s | %s | %s | %s | %s | %s |\n' "$@" >> "$ROWS"; }

# r <label> <cmd...>: run one command; stdout to $W/out (and $OUT if set)
# Flags: sanitizer/assert output, death by signal, timeout, or (with
# EXPECT=0/1) an unexpected exit status.  Returns the exit status.
r() {
	local label=$1; shift
	n=$((n + 1))
	if declare -F "$1" > /dev/null; then
		set -- bash -c "$(declare -f "$1" vdevs rep); \"\$@\"" _ "$@"
	fi
	/usr/bin/time -f '%e %M' -o "$W/time" timeout -k 10 "$LIMIT" "$@" > "$W/out" 2> "$W/err"
	local rc=$? secs rss note="" flag=""
	read -r secs rss < <(tail -n 1 "$W/time" 2>/dev/null)
	[ -n "${OUT:-}" ] && cp "$W/out" "$OUT"
	if grep -q -E "$SANRE" "$W/err" "$W/out"; then
		flag="SAN"
	elif [ $rc -ge 124 ] && [ $rc != 255 ]; then
		flag="SIG/TIMEOUT"
	elif [ -n "${EXPECT:-}" ] && [ "$rc" != "$EXPECT" ]; then
		flag="RC"
	fi
	note=$( (grep -m1 -E "$SANRE" "$W/err" || grep -m1 . "$W/err") | tr '|\n' '/ ' | cut -c1-180)
	row "$n" "$label" "$rc" "${secs:-?}" "$(( ${rss:-0} / 1024 ))" "$flag $note"
	if [ -n "$flag" ] || [ -n "${KEEP:-}" ]; then
		{
			echo "### $n $label (rc=$rc $flag)"
			printf '%q ' "$@"; echo
		} >> "$LOGDIR/cmds.txt"
		head -c 200000 "$W/err" > "$LOGDIR/$n.err"
		head -c 200000 "$W/out" > "$LOGDIR/$n.out"
	fi
	[ -n "$flag" ] && echo "| $n | $label | $rc | $flag $note |" >> "$FLAGS"
	return $rc
}

# rs <label> <shell string>: same as r, through bash -c (pipes)
rs() { local l=$1; shift; r "$l" bash -o pipefail -c "$*"; }

# j <label> <cmd...>: run and check that stdout is valid JSON
j() {
	local label=$1; shift
	r "$label" "$@"
	local rc=$?
	if [ $rc = 0 ] && ! python3 -c 'import json,sys; json.load(sys.stdin)' < "$W/out" 2> "$W/jerr"; then
		n=$((n + 1))
		row "$n" "$label (json check)" - - - "JSON INVALID $(tail -1 "$W/jerr" | cut -c1-150)"
		echo "| $n | $label | json | JSON INVALID $(tail -1 "$W/jerr" | cut -c1-150) |" >> "$FLAGS"
		head -c 200000 "$W/out" > "$LOGDIR/$n.out"
		{ echo "### $n $label (json invalid)"; printf '%q ' "$@"; echo; } >> "$LOGDIR/cmds.txt"
	fi
	return $rc
}

say() { n=$((n + 1)); row "$n" "-- $*" - - - ""; }

vdevs() { # vdevs <prefix> <count> <size>
	local i
	for i in $(seq 1 "$2"); do truncate -s "$3" "$1$i"; echo "$1$i"; done
}

mkpool() { # mkpool <name> <vdev...>
	local p=$1; shift
	zpool create -f -O mountpoint="$W/mnt/$p" "$p" "$@"
}

cleanup() {
	zpool list -H -o name 2>/dev/null | while read -r p; do zpool destroy -f "$p"; done
}

. "$(dirname "$0")/zfs-explore-groups.sh"

echo "zfs: $(zfs version | paste -sd ' ')"
"g_$group"
cleanup

{
	echo "### $group (scale $SCALE)"
	echo
	echo "flagged: $(wc -l < "$FLAGS") of $n"
	echo
	if [ -s "$FLAGS" ]; then
		echo "| # | command | rc | flag / first stderr line |"
		echo "|---|---|---|---|"
		cat "$FLAGS"
		echo
	fi
	echo "<details><summary>all rows</summary>"
	echo
	echo "| # | command | rc | s | MB | flag / first stderr line |"
	echo "|---|---|---|---|---|---|"
	cat "$ROWS"
	echo
	echo "</details>"
} > "$LOGDIR/summary.md"
cat "$LOGDIR/summary.md"
