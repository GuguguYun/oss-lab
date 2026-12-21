#!/bin/bash
# Profile mkfs.btrfs --rootdir of several builds on one source tree: wall/user/sys
# time, perf call graphs and strace syscall counts. Prints markdown, keeps raw
# output in $OUT. Run as root.
#
# usage: btrfs-mkfs-profile.sh <src tree> <small src tree> <name>=<mkfs.btrfs> ...
#   builds whose name ends in "-fp" are also profiled with perf and strace
#
# env: W (scratch dir, tmpfs), OUT (raw output dir), PERF (perf binary), REPS (default 3)
set -u
src=$1 small=$2; shift 2
names=(); declare -A bin
for s in "$@"; do names+=("${s%%=*}"); bin[${s%%=*}]=${s#*=}; done
W=${W:-/mnt/w}
OUT=${OUT:-$PWD/out}
REPS=${REPS:-3}
PERF=${PERF:-perf}
mkdir -p "$OUT"

newimg() { rm -f "$W/img"; truncate -s 24G "$W/img"; }

echo "### Timing: mkfs.btrfs -f --rootdir ($(find "$src" -type f | wc -l) files)"
echo
echo "| run | build | wall s | user s | sys s | max RSS MB |"
echo "|---|---|---|---|---|---|"
for ((r = 1; r <= REPS; r++)); do
	for name in "${names[@]}"; do
		newimg
		/usr/bin/time -f '%e %U %S %M' -o "$W/time" "${bin[$name]}" -f --rootdir "$src" "$W/img" > "$OUT/mkfs-$name.out" 2>&1
		read -r e u s m < <(tail -n 1 "$W/time")
		echo "| $r | $name | $e | $u | $s | $((m / 1024)) |"
	done
done
echo

for name in "${names[@]}"; do
	case $name in *-fp) ;; *) continue ;; esac
	b=${bin[$name]}

	newimg
	"$PERF" stat -e task-clock,context-switches,page-faults,cycles,instructions,cache-misses \
		-o "$OUT/perf-stat-$name.txt" "$b" -f --rootdir "$src" "$W/img" > /dev/null 2>&1

	newimg
	"$PERF" record -F 1999 -g -o "$OUT/perf-$name.data" "$b" -f --rootdir "$src" "$W/img" > /dev/null 2> "$OUT/perf-record-$name.err"
	"$PERF" report -i "$OUT/perf-$name.data" --stdio --no-children -g none --percent-limit 0.3 \
		--sort dso,sym > "$OUT/perf-flat-$name.txt" 2> /dev/null
	"$PERF" report -i "$OUT/perf-$name.data" --stdio --no-children -g caller,0.5,callee --percent-limit 1 \
		> "$OUT/perf-graph-$name.txt" 2> /dev/null
	"$PERF" report -i "$OUT/perf-$name.data" --stdio --children --percent-limit 2 -g none \
		--sort sym > "$OUT/perf-children-$name.txt" 2> /dev/null

	newimg
	strace -c -f -o "$OUT/strace-c-$name.txt" "$b" -f --rootdir "$src" "$W/img" > /dev/null 2>&1

	# every syscall on a tiny tree, to see what is done per file
	newimg
	strace -f -o "$OUT/strace-small-$name.txt" "$b" -f --rootdir "$small" "$W/img" > /dev/null 2>&1

	echo "### $name"
	echo
	echo '```'
	grep -E 'task-clock|context|faults|cycles|instructions|cache|elapsed|user|sys' "$OUT/perf-stat-$name.txt"
	echo '```'
	echo
	echo "flat profile (self time):"
	echo
	echo '```'
	grep -v '^#' "$OUT/perf-flat-$name.txt" | grep . | head -45
	echo '```'
	echo
	echo "inclusive time (children):"
	echo
	echo '```'
	grep -v '^#' "$OUT/perf-children-$name.txt" | grep . | head -45
	echo '```'
	echo
	echo "syscalls:"
	echo
	echo '```'
	head -40 "$OUT/strace-c-$name.txt"
	echo '```'
	echo
done
rm -f "$W/img"
