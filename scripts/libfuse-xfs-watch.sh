#!/bin/bash
# Hang watchdog for libfuse-xfs.sh run, as root:
#   libfuse-xfs-watch.sh <timeout s>
# Keeps the name of the running test in $LOGDIR/current (and tests.log).
# When a test runs longer than the timeout it saves process, kernel and
# daemon stacks in $LOGDIR/hangs/, aborts every FUSE connection and kills
# the test, so that check records a failure and goes on.
set -u
timeout=$1
LOGDIR=/var/tmp/lfxfs
last= hung=

descendants() {
	local c
	for c in $(pgrep -P "$1"); do
		descendants "$c"
		echo "$c"
	done
}

kill_test() {
	local pid=$1 cg
	cg=$(sed -n 's/^0:://p' "/proc/$pid/cgroup" 2> /dev/null)
	# check runs each test in its own systemd scope, fs<test>.scope
	if [[ $cg == */fs*.scope ]] && [ -e "/sys/fs/cgroup$cg/cgroup.kill" ]; then
		echo 1 > "/sys/fs/cgroup$cg/cgroup.kill"
	else
		# shellcheck disable=SC2046
		kill -KILL $(descendants "$pid") "$pid" 2> /dev/null
	fi
}

hang() {
	local pid=$1 name=$2 et=$3 c p
	echo "$(date '+%F %T') $name timeout after ${et}s" >> $LOGDIR/hangs.log
	echo "libfuse-xfs: $name still running after ${et}s, aborting FUSE connections" > /dev/kmsg
	{
		echo "== $name running ${et}s"
		ps -eo pid,ppid,stat,wchan:32,etimes,args
		for c in /sys/fs/fuse/connections/*; do
			echo "connection ${c##*/}: waiting=$(cat "$c/waiting" 2> /dev/null)"
		done
		for p in $(ps -eo pid=,stat= | awk '$2 ~ /^D/ { print $1 }'); do
			echo "== D $p: $(tr '\0' ' ' < "/proc/$p/cmdline" 2> /dev/null)"
			cat "/proc/$p/stack" 2> /dev/null
		done
		for p in $(pgrep -f '^/opt/lf/'); do
			echo "== daemon $p: $(tr '\0' ' ' < "/proc/$p/cmdline" 2> /dev/null)"
			timeout 120 gdb -p "$p" -batch -nx -ex 'set pagination off' \
				-ex 'info threads' -ex 'thread apply all bt' 2>&1 | head -2000
		done
	} > "$LOGDIR/hangs/${name//\//-}.txt" 2>&1
	echo w > /proc/sysrq-trigger
	for c in /sys/fs/fuse/connections/*/abort; do
		echo 1 > "$c" 2> /dev/null
	done
	sleep 5
	kill_test "$pid"
}

while sleep 5; do
	# the test script itself is the oldest process running tests/<dir>/<nnn>
	line=$(ps -eo pid=,etimes=,args= | awk '
		$4 ~ /^(\.\/)?tests\/[a-z]+\/[0-9]+$/ && $2 >= max { max = $2; l = $1 " " $2 " " $4 }
		END { print l }')
	[ -n "$line" ] || continue
	read -r pid et name <<< "$line"
	name=${name#./}
	name=${name#tests/}
	if [ "$name" != "$last" ]; then
		echo "$name" > $LOGDIR/current
		echo "$(date '+%F %T') $name" >> $LOGDIR/tests.log
		last=$name
	fi
	if [ "$et" -ge "$timeout" ]; then
		if [ "$pid" = "$hung" ]; then
			kill_test "$pid"
		else
			hung=$pid
			hang "$pid" "$name" "$et"
		fi
	fi
done
