#!/bin/bash
# Profile logrotate builds on one scenario at one size: syscall counts
# (strace -c) and the hottest functions (perf, if available).
#
# usage: logrotate-profile.sh <scenario> <n> label=binary...
set -u

scenario=$1
n=$2
shift 2

here=$(cd "$(dirname "$0")" && pwd)
work=${WORK:-$PWD/work}
mkdir -p "$work" profile

case $scenario in
state | state-expired | nonforce) args="" ;;
dryrun) args="-d -f" ;;
*) args="-f" ;;
esac

for spec in "$@"; do
	label=${spec%%=*}
	bin=${spec#*=}
	root=$work/profile-$scenario-$label

	echo "#### $scenario, n=$n, $label"
	echo
	rm -rf "$root"
	python3 "$here/logrotate-gen.py" "$scenario" "$n" "$root"
	# shellcheck disable=SC2086
	strace -f -c -o "profile/$scenario-$label.strace" "$bin" $args -s "$root/state" "$root/main.conf" \
		> /dev/null 2>&1
	echo '```'
	head -14 "profile/$scenario-$label.strace"
	echo '```'

	if command -v perf > /dev/null; then
		rm -rf "$root"
		python3 "$here/logrotate-gen.py" "$scenario" "$n" "$root"
		# shellcheck disable=SC2086
		perf record -q -F 499 -g -o "profile/$scenario-$label.perf" \
			"$bin" $args -s "$root/state" "$root/main.conf" > /dev/null 2>&1
		echo
		echo '```'
		perf report -q -i "profile/$scenario-$label.perf" --stdio --no-children \
			--sort symbol --percent-limit 2 -g none 2> /dev/null | grep -v '^$' | head -25
		echo '```'
	fi
	echo
	rm -rf "$root"
done
