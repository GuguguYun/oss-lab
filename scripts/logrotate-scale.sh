#!/bin/bash
# Time logrotate builds on one scenario at growing sizes, on the same machine.
#
# usage: logrotate-scale.sh [-t timeout] [-l limit] <scenario> "<sizes>" label=binary...
#
# Prints markdown table rows.  A build that needs more than <limit> seconds
# (or hits <timeout>) at one size is not run at the larger sizes.
set -u

timeout=600
limit=300
while getopts t:l: opt; do
	case $opt in
	t) timeout=$OPTARG ;;
	l) limit=$OPTARG ;;
	*) exit 2 ;;
	esac
done
shift $((OPTIND - 1))

scenario=$1
sizes=$2
shift 2

here=$(cd "$(dirname "$0")" && pwd)
work=${WORK:-$PWD/work}
mkdir -p "$work" logs

declare -A prev_t prev_n stopped

args_for() {
	case $scenario in
	state | state-expired | nonforce) echo "" ;;
	dryrun) echo "-d -f" ;;
	*) echo "-f" ;;
	esac
}

check() {
	local root=$1 n=$2 today
	today=$(date +%Y%m%d)
	case $scenario in
	glob | shared | snippets | nonforce)
		echo "$(find "$root/logs" -maxdepth 1 -name '*.log.1' | wc -l)/$n .1" ;;
	dryrun)
		echo "$(find "$root/logs" -maxdepth 1 -name '*.log.1' | wc -l)/0 .1" ;;
	dateext)
		echo "$(find "$root/logs" -maxdepth 1 -name "*.log-$today" | wc -l)/$n today, $(find "$root/logs" -maxdepth 1 -name '*.log-*' | wc -l)/$((n * 3)) rotated" ;;
	delaycompress)
		echo "$(find "$root/logs" -maxdepth 1 -name "*.log-$today" | wc -l)/$n today, $(find "$root/logs" -maxdepth 1 -name '*.gz' | wc -l)/$n .gz" ;;
	olddir)
		echo "$(find "$root/logs/old" -maxdepth 1 -name "*.log-$today" | wc -l)/$n today, $(find "$root/logs/old" -maxdepth 1 -name '*.log-*' | wc -l)/$((n * 3)) rotated" ;;
	unlimited)
		echo "$(find "$root/logs" -maxdepth 1 -name '*.log.3' | wc -l)/$n .3" ;;
	state)
		echo "$(($(wc -l < "$root/state") - 1))/$((n + 1)) entries" ;;
	state-expired)
		echo "$(($(wc -l < "$root/state") - 1))/1 entries" ;;
	esac
}

for n in $sizes; do
	for spec in "$@"; do
		label=${spec%%=*}
		bin=${spec#*=}
		if [ -n "${stopped[$label]:-}" ]; then
			echo "| $scenario | $n | $label | skipped (${stopped[$label]}) | | | | | | |"
			continue
		fi
		root=$work/$scenario-$n-$label
		rm -rf "$root"
		python3 "$here/logrotate-gen.py" "$scenario" "$n" "$root"
		sync
		err=logs/$scenario-$n-$label.err
		# shellcheck disable=SC2046
		/usr/bin/time -f '%e %M' -o "$work/time" \
			timeout "$timeout" "$bin" $(args_for) -s "$root/state" "$root/main.conf" \
			> /dev/null 2> "$err"
		rc=$?
		read -r secs rss < <(tail -1 "$work/time")
		[ "$rc" = 124 ] && secs="timeout>$timeout"
		errors=$(grep -c '^error' "$err")
		first=$(grep -m1 '^error' "$err" | cut -c1-90 | sed 's/|/\\|/g')
		if [ "$(stat -c %s "$err")" -gt 1000000 ]; then
			# keep the artifact small (dryrun prints debug output)
			{ grep -m50 '^error' "$err"; head -c 200000 "$err"; } > "$err.head"
			rm -f "$err"
		fi
		growth=""
		if [ -n "${prev_t[$label]:-}" ] && [ "$rc" != 124 ]; then
			growth=$(awk -v t="$secs" -v pt="${prev_t[$label]}" -v n="$n" -v pn="${prev_n[$label]}" \
				'BEGIN { r = n / pn; if (pt > 0) printf "x%.1f (lin x%.1f, quad x%.1f)", t / pt, r, r * r }')
		fi
		# the names of all files left, to compare the results of the builds
		tree=$(cd "$root" && find logs | sort | md5sum | cut -c1-8)
		echo "| $scenario | $n | $label | $secs | $((rss / 1024)) | $rc | $(check "$root" "$n") | $tree | $errors $first | $growth |"
		if [ "$rc" = 124 ]; then
			stopped[$label]="timed out at $n"
		elif awk -v t="$secs" -v l="$limit" 'BEGIN { exit !(t > l) }'; then
			stopped[$label]="${secs}s at $n"
		fi
		prev_t[$label]=$secs
		prev_n[$label]=$n
		rm -rf "$root"
	done
done
