#!/bin/bash
# Time pidstat against N idle threads in one process, or N idle processes.
# pidstat-scale.sh <threads|procs> <n> <label>=<pidstat binary>...
# Prints one markdown table row per binary and command.
set -u

here=$(dirname "$(readlink -f "$0")")
mode=$1 n=$2
shift 2

unit=pidstat-bench-$$
rm -f /tmp/spawn.out /tmp/spawn.err
sudo systemd-run --scope --quiet --unit="$unit" -p TasksMax=infinity \
	setsid "$here/spawn" "$mode" "$n" > /tmp/spawn.out 2> /tmp/spawn.err &
for _ in $(seq 600); do
	grep -q ready /tmp/spawn.out 2>/dev/null && break
	[ -s /tmp/spawn.err ] && break
	sleep 1
done
if ! grep -q ready /tmp/spawn.out; then
	echo "| $mode | $n | spawn failed: $(tr '\n' ' ' < /tmp/spawn.err) | | | | |"
	sudo systemctl stop "$unit.scope" 2>/dev/null
	exit 0
fi
leader=$(pgrep -o -x spawn)
tasks=$(awk '{ split($4, a, "/"); print a[2] }' /proc/loadavg)

if [ "$mode" = threads ]; then
	cmds=("-t -p $leader" "-t -p $leader 1 1" "-t")
else
	cmds=("" "1 1")
fi

for spec in "$@"; do
	label=${spec%%=*} bin=${spec#*=}
	for args in "${cmds[@]}"; do
		s=$(date +%s%N)
		# shellcheck disable=SC2086
		timeout 900 "$bin" $args > /tmp/pidstat.out 2> /tmp/pidstat.err
		rc=$?
		e=$(date +%s%N)
		ms=$(( (e - s) / 1000000 ))
		printf '| %s | %s | %s | `pidstat %s` | %d.%03d | %s | %s |\n' \
			"$mode" "$n" "$label" "$args" $((ms / 1000)) $((ms % 1000)) \
			"$rc" "$(grep -c . /tmp/pidstat.out)"
	done
done
echo "<!-- tasks on the system during $mode $n: $tasks -->"
sudo systemctl stop "$unit.scope"
