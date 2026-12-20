#!/bin/bash
# Time lsfd and lsof with many processes holding many file descriptors.
# Run as root: fd-scale.sh <label> <lsfd> <procs>x<fds>...
set -u

here=$(dirname "$(readlink -f "$0")")

# best wall time of 2 runs in milliseconds
best() {
	local b="" s e t
	for _ in 1 2; do
		s=$(date +%s%N)
		"$@" > /dev/null 2>&1
		e=$(date +%s%N)
		t=$(( (e - s) / 1000 ))
		if [ -z "$b" ] || [ "$t" -lt "$b" ]; then b=$t; fi
	done
	printf '%d.%03d' $((b / 1000)) $((b % 1000))
}

label=$1 lsfd=$2
shift 2
for spec in "$@"; do
	procs=${spec%x*} fds=${spec#*x}
	pids=()
	for _ in $(seq 1 "$procs"); do
		python3 "$here/hold-fds.py" "$fds" > /dev/null &
		pids+=($!)
	done
	# wait until all holders opened their descriptors
	for _ in $(seq 1 120); do
		open=0
		for p in "${pids[@]}"; do
			n=$(ls /proc/$p/fd 2>/dev/null | wc -l)
			[ "$n" -ge "$fds" ] && open=$((open + 1))
		done
		[ "$open" -eq "$procs" ] && break
		sleep 1
	done
	one=${pids[0]}
	total=$(cat /proc/sys/fs/file-nr | awk '{print $1}')

	printf '| %s | %s | %s | %s | %s | %s | %s | %s |\n' \
		"$label" "$spec" "$total" \
		"$(best "$lsfd")" \
		"$(best "$lsfd" -p "$one")" \
		"$(best "$lsfd" -Q "PID == $one")" \
		"$(best lsof -n -P)" \
		"$(best lsof -n -P -p "$one")"

	kill "${pids[@]}" 2>/dev/null
	wait 2>/dev/null
done
