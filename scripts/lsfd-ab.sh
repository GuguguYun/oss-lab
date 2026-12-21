#!/bin/bash
# Compare two lsfd builds on the same set of fd holders: speed and output.
# Run as root: lsfd-ab.sh <base lsfd> <head lsfd> <outdir> <rounds> <procs>x<fds>...
set -u

here=$(dirname "$(readlink -f "$0")")
base=$1 head=$2 out=$3 rounds=$4
shift 4
mkdir -p "$out"

holders=()
start_holders() {
	local procs=${1%x*} fds=${1#*x} open p n
	holders=()
	for _ in $(seq 1 "$procs"); do
		python3 "$here/hold-fds.py" "$fds" > /dev/null &
		holders+=($!)
	done
	for _ in $(seq 1 120); do
		open=0
		for p in "${holders[@]}"; do
			n=$(ls /proc/$p/fd 2>/dev/null | wc -l)
			[ "$n" -ge "$fds" ] && open=$((open + 1))
		done
		[ "$open" -eq "$procs" ] && break
		sleep 1
	done
}
stop_holders() {
	kill "${holders[@]}" 2>/dev/null
	wait 2>/dev/null
}

ms() {
	local s e
	s=$(date +%s%N)
	"$@" > /dev/null 2>&1
	e=$(date +%s%N)
	echo $(( (e - s) / 1000000 ))
}

# "best median" of a list of numbers
stats() {
	tr ' ' '\n' | grep . | sort -n | awk '{ v[NR] = $1 } END { printf "%d %d", v[1], v[int((NR + 1) / 2)] }'
}

# time base and head alternately; print a table row
timing() {
	local label=$1 b="" h="" sb sh
	shift
	for _ in $(seq 1 "$rounds"); do
		b="$b $(ms "$base" "$@")"
		h="$h $(ms "$head" "$@")"
	done
	sb=$(echo "$b" | stats)
	sh=$(echo "$h" | stats)
	printf '| %s | `lsfd %s` | %s | %s | %s | %s | %s |\n' "$spec" "$*" \
		"${sb% *}" "${sh% *}" "${sb#* }" "${sh#* }" \
		"$(awk -v a="${sb#* }" -v b="${sh#* }" 'BEGIN { printf "%.2f", a / b }')"
}

# output of both builds, restricted to the holders where a full run is needed
same() {
	local name=$1 filter=$2
	shift 2
	local rb rh
	"$base" "$@" > "$out/$name.base" 2> "$out/$name.base.err"
	rb=$?
	"$head" "$@" > "$out/$name.head" 2> "$out/$name.head.err"
	rh=$?
	if [ $rb -ne 0 ] || [ $rh -ne 0 ] || [ -s "$out/$name.base.err" ] || [ -s "$out/$name.head.err" ]; then
		{
			echo "base exit $rb, $(wc -l < "$out/$name.base") lines; head exit $rh, $(wc -l < "$out/$name.head") lines"
			echo "base stderr:"; head -5 "$out/$name.base.err"
			echo "head stderr:"; head -5 "$out/$name.head.err"
		} > "$out/$name.stderr.diff"
	fi
	if [ -n "$filter" ]; then
		awk -v pids="$filter" 'BEGIN { split(pids, p, ","); for (i in p) keep[p[i]] = 1 } keep[$1]' \
			"$out/$name.base" > "$out/$name.base.f"
		awk -v pids="$filter" 'BEGIN { split(pids, p, ","); for (i in p) keep[p[i]] = 1 } keep[$1]' \
			"$out/$name.head" > "$out/$name.head.f"
		mv "$out/$name.base.f" "$out/$name.base"
		mv "$out/$name.head.f" "$out/$name.head"
	fi
	if cmp -s "$out/$name.base" "$out/$name.head"; then
		printf '| %s | `lsfd %s` | %s | identical |\n' "$spec" "$*" "$(wc -l < "$out/$name.base")"
	else
		printf '| %s | `lsfd %s` | %s | **DIFFERENT** (%s lines differ) |\n' "$spec" "$*" \
			"$(wc -l < "$out/$name.base")" "$(diff "$out/$name.base" "$out/$name.head" | grep -c '^[<>]')"
		diff "$out/$name.base" "$out/$name.head" | head -20 > "$out/$name.diff"
	fi
}

cols=$("$base" -H -r | awk '$1 != "PID" { print $1 }' | paste -sd, -)
timings="" outputs=""
for spec in "$@"; do
	start_holders "$spec"
	pids=$(IFS=,; echo "${holders[*]}")
	timings="$timings$(timing "$spec")
$(timing "$spec" -p "${holders[0]}")
$(timing "$spec" -r)
"
	outputs="$outputs$(same "$spec-full-all" "$pids" -r -o "PID,$cols")
$(same "$spec-full-default" "$pids" -r -o PID,COMMAND,USER,ASSOC,XMODE,TYPE,SOURCE,MNTID,INODE,NAME)
$(same "$spec-p-default" "" -p "$pids")
$(same "$spec-p-json" "" -J -p "$pids")
$(same "$spec-p-all" "" -o "PID,$cols" -p "$pids")
"
	stop_holders
done

echo "### Time in ms, base and head run alternately, $rounds rounds each"
echo
echo "| procs x fds | command | base best | head best | base median | head median | median base/head |"
echo "|---|---|---|---|---|---|---|"
printf '%s' "$timings"
echo
echo "### Output, base vs head (full runs keep only the holder processes)"
echo
echo "| procs x fds | command | lines | result |"
echo "|---|---|---|---|"
printf '%s' "$outputs"
for d in "$out"/*.diff; do
	[ -e "$d" ] || continue
	echo
	echo "#### $(basename "$d")"
	echo '```'
	cat "$d"
	echo '```'
done
