#!/bin/bash
# A thread exits and a new process gets its TID as PID between two pidstat
# samples. pidstat-reuse.sh <label> <pidstat binary> <runs>
# Prints one markdown table row per run.
set -u

here=$(dirname "$(readlink -f "$0")")
label=$1 bin=$2 runs=$3
export ASAN_OPTIONS=detect_leaks=0

for run in $(seq "$runs"); do
	rm -f /tmp/trig /tmp/reuse.out /tmp/ps.out /tmp/ps.err
	mkfifo /tmp/trig
	sudo "$here/reuse" < /tmp/trig > /tmp/reuse.out 2>&1 &
	exec 3> /tmp/trig
	for _ in $(seq 100); do grep -q ready /tmp/reuse.out && break; sleep 0.1; done
	read -r _ apid tid < /tmp/reuse.out

	"$bin" -t -p ALL 3 1 > /tmp/ps.out 2> /tmp/ps.err &
	ps_pid=$!
	sleep 0.5
	echo go >&3
	for _ in $(seq 20); do grep -q 'reused\|failed' /tmp/reuse.out && break; sleep 0.1; done
	wait $ps_pid
	rc=$?
	exec 3>&-

	reused=$(grep -o 'reused.*' /tmp/reuse.out || echo "no reuse: $(tail -1 /tmp/reuse.out)")
	asan=$(grep -m1 -o 'ERROR: AddressSanitizer: [a-z-]*' /tmp/ps.err || echo none)
	# Lines for the reused number: the new process and its thread
	lines=$(awk -v t="$tid" '$0 ~ "[ ]" t "[ ]" { n++ } END { print n + 0 }' /tmp/ps.out)
	printf '| %s | %s | %s %s | %s | %s | %s | %s |\n' "$label" "$run" "$apid" "$tid" \
		"$reused" "$rc" "$asan" "$lines"
	{
		echo "== $label run $run: process $apid, thread $tid"
		cat /tmp/reuse.out
		grep -E "[ ]($apid|$tid)[ ]" /tmp/ps.out
		head -40 /tmp/ps.err
	} >> details.txt

	sudo pkill -9 -x reuse
	wait 2>/dev/null
done
