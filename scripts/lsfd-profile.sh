#!/bin/bash
# Profile a full lsfd run against lsof with many processes holding many fds.
# Run as root: lsfd-profile.sh <lsfd> <outdir> <procs>x<fds> <procs>x<fds for strace>
set -u

here=$(dirname "$(readlink -f "$0")")
lsfd=$1 out=$2 spec=$3 tspec=$4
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

# best of 3 by wall time: "wall user sys maxrss_kb"
measure() {
	local best="" t
	for _ in 1 2 3; do
		/usr/bin/time -f '%e %U %S %M' -o "$out/time.tmp" "$@" > /dev/null 2>&1
		t=$(cat "$out/time.tmp")
		if [ -z "$best" ] || awk -v a="${t%% *}" -v b="${best%% *}" 'BEGIN { exit !(a < b) }'; then
			best=$t
		fi
	done
	echo "$best"
}

row() {
	local name=$1 r
	shift
	r=$(measure "$@")
	set -- $r
	printf '| `%s` | %s | %s | %s | %s |\n' "$name" "$1" "$2" "$3" "$(( $4 / 1024 ))"
}

start_holders "$spec"
echo "### Timing with $spec holders ($(awk '{print $1}' /proc/sys/fs/file-nr) open files system wide), best of 3"
echo
echo "| command | wall s | user s | sys s | max RSS MB |"
echo "|---|---|---|---|---|"
row "lsfd" "$lsfd"
row "lsfd -r" "$lsfd" -r
row "lsfd -n -o PID" "$lsfd" -n -o PID
row "lsfd -o COMMAND,PID,USER,ASSOC" "$lsfd" -o COMMAND,PID,USER,ASSOC
row "lsfd -o XMODE,TYPE" "$lsfd" -o XMODE,TYPE
row "lsfd -o SOURCE,MNTID,INODE" "$lsfd" -o SOURCE,MNTID,INODE
row "lsfd -o NAME" "$lsfd" -o NAME
row "lsof -n -P" lsof -n -P
row "lsof -n -P -l" lsof -n -P -l
echo

if command -v perf > /dev/null; then
	for who in lsfd lsof; do
		if [ $who = lsfd ]; then cmd=("$lsfd"); else cmd=(lsof -n -P); fi
		perf record -q -F 1999 -g -o "$out/$who.data" -- "${cmd[@]}" > /dev/null 2> "$out/$who.record.err"
		perf report -i "$out/$who.data" --stdio --no-children --sort dso -g none \
			> "$out/$who-dso.txt" 2> /dev/null
		perf report -i "$out/$who.data" --stdio --no-children --sort dso,sym -g none --percent-limit 0.3 \
			> "$out/$who-self.txt" 2> /dev/null
		perf report -i "$out/$who.data" --stdio --children --sort sym -g none --percent-limit 1 \
			> "$out/$who-children.txt" 2> /dev/null
		perf report -i "$out/$who.data" --stdio --no-children --sort sym --percent-limit 2 \
			-g caller,0.5,callee,function,percent > "$out/$who-callers.txt" 2> /dev/null
		if [ -d "$here/../FlameGraph" ]; then
			perf script -i "$out/$who.data" 2> /dev/null \
				| "$here/../FlameGraph/stackcollapse-perf.pl" > "$out/$who.folded"
			"$here/../FlameGraph/flamegraph.pl" --title "$who" "$out/$who.folded" > "$out/$who.svg"
		fi
		echo "### perf: $who by DSO"
		echo
		echo '```'
		grep -v '^#' "$out/$who-dso.txt" | grep -v '^$' | head -12
		echo '```'
		echo
		echo "### perf: $who self time by symbol"
		echo
		echo '```'
		grep -v '^#' "$out/$who-self.txt" | grep -v '^$' | head -40
		echo '```'
		echo
		echo "### perf: $who inclusive time by symbol"
		echo
		echo '```'
		grep -v '^#' "$out/$who-children.txt" | grep -v '^$' | head -40
		echo '```'
		echo
	done
else
	echo "perf is not available"
	echo
fi

for who in lsfd lsof; do
	if [ $who = lsfd ]; then cmd=("$lsfd"); else cmd=(lsof -n -P); fi
	strace -f -c -o "$out/$who-strace-c.txt" "${cmd[@]}" > /dev/null 2>&1
	echo "### strace -c: $who ($spec)"
	echo
	echo '```'
	cat "$out/$who-strace-c.txt"
	echo '```'
	echo
done
stop_holders

# per-fd system calls, by call and path pattern
start_holders "$tspec"
nfds=$(( ${tspec%x*} * ${tspec#*x} ))
for who in lsfd lsof; do
	if [ $who = lsfd ]; then cmd=("$lsfd"); else cmd=(lsof -n -P); fi
	strace -f -qq -o "$out/$who.trace" "${cmd[@]}" > /dev/null 2>&1
	awk '{
		line = $0
		sub(/^[0-9]+ +/, "", line)
		name = line
		sub(/\(.*/, "", name)
		path = ""
		if (name !~ /^(read|write|pread64|pwrite64|getdents64|sendto|recvfrom|sendmsg|recvmsg|ioctl)$/ &&
		    match(line, /"[^"]*"/)) {
			path = substr(line, RSTART + 1, RLENGTH - 2)
			gsub(/[0-9]+/, "N", path)
		}
		print name, path
	}' "$out/$who.trace" | sort | uniq -c | sort -rn > "$out/$who-calls.txt"
	echo "### system calls by kind: $who ($tspec holders, $nfds held fds; per fd = count / $nfds)"
	echo
	echo '```'
	awk -v n="$nfds" '{ printf "%9d %7.2f  %s\n", $1, $1 / n, substr($0, index($0, $2)) }' "$out/$who-calls.txt" | head -30
	echo '```'
	echo
done
stop_holders
rm -f "$out/time.tmp" "$out/lsfd.trace" "$out/lsof.trace"
