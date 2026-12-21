#!/bin/bash
# Time sadc -S DISK, iostat -j id and sar -d -j id with N loop devices
# (each read once so they have I/O) and N wwn-0x links in /dev/disk/by-id.
#   dangling: the links point to devices that do not exist, so no loop
#             device has a wwn link (virtual disks, disks without a WWN)
#   linked:   link i points to loop device i (every disk has a WWN)
# disk-scale.sh <dangling|linked> "<sizes>" <label>=<dir with sadc, sar, iostat>...
# Prints markdown tables; strace call counts go to strace.md.
# ONLY: extended regex, run only the commands it matches (sar needs sadc).
set -u

mode=$1 sizes=$2
shift 2
work=/tmp/disk-scale
mkdir -p "$work"
: > "$work/loops.txt"
: > "$work/skip.txt"
limit=600

attach_loops() {
	local want=$1 have
	have=$(wc -l < "$work/loops.txt")
	while [ "$have" -lt "$want" ]; do
		truncate -s 1M "$work/img$have"
		sudo losetup -r -f --show "$work/img$have" >> "$work/loops.txt" || return 1
		have=$((have + 1))
	done
	sudo udevadm settle --timeout=600
	# A device without I/O is skipped by sadc and iostat
	sudo xargs -a "$work/loops.txt" -P 8 -I{} \
		dd if={} of=/dev/null bs=4096 count=1 iflag=direct status=none
}

make_links() {
	local want=$1
	sudo find /dev/disk/by-id -maxdepth 1 -name 'wwn-0x5000c5ff*' -delete
	sudo MODE="$mode" WANT="$want" LOOPS="$work/loops.txt" bash -c '
		i=0
		while read -r dev && [ $i -lt $WANT ]; do
			if [ $MODE = linked ]; then t=../../${dev#/dev/}; else t=../../sdzz$i; fi
			ln -s $t /dev/disk/by-id/wwn-0x5000c5ff$(printf %08x $i)
			i=$((i + 1))
		done < $LOOPS'
}

# run <n> <label> <name> <command...>
run() {
	local n=$1 label=$2 name=$3 rc s e
	shift 3
	[[ $name =~ ${ONLY:-.} ]] || return
	if grep -qxF "$label $name" "$work/skip.txt"; then
		printf '| %s | %s | %s | `%s` | skipped (over %ss at a smaller size) | | | | |\n' \
			"$mode" "$n" "$label" "$name" "$limit"
		return
	fi
	/usr/bin/time -f '%e %U %S' -o "$work/time" timeout $limit "$@" > "$work/out" 2> "$work/err"
	rc=$?
	[ $rc = 124 ] && echo "$label $name" >> "$work/skip.txt"
	read -r e u s < <(tail -1 "$work/time")
	printf '| %s | %s | %s | `%s` | %s | %s | %s | %s | %s |\n' \
		"$mode" "$n" "$label" "$name" "$e" "$u" "$s" "$rc" \
		"$(grep -cE 'loop|wwn-0x5000c5ff' "$work/out")"
}

# calls <strace -c output> <syscall>
calls() {
	awk -v c="$2" '$NF == c { print $4; f = 1 } END { if (!f) print 0 }' "$1"
}

trace() {
	local n=$1 label=$2 name=$3 out=$work/strace.txt
	shift 3
	[[ $name =~ ${ONLY:-.} ]] || return
	sudo strace -f -c -o "$out" -e trace=readlink,access,faccessat,faccessat2,openat,getdents64 \
		"$@" > /dev/null 2>&1
	printf '| %s | %s | %s | `%s` | %s | %s | %s | %s |\n' "$mode" "$n" "$label" "$name" \
		"$(calls "$out" readlink)" "$(( $(calls "$out" access) + $(calls "$out" faccessat) + $(calls "$out" faccessat2) ))" \
		"$(calls "$out" openat)" "$(calls "$out" getdents64)" >> strace.md
}

echo "| mode | N | build | command | wall (s) | user (s) | sys (s) | exit | output lines (loop or wwn-0x5000c5ff) |"
echo "|---|---|---|---|---|---|---|---|---|"
{
	echo "| mode | N | build | command | readlink | access | openat | getdents64 |"
	echo "|---|---|---|---|---|---|---|---|"
} > strace.md

for n in $sizes; do
	attach_loops "$n" || { echo "| $mode | $n | losetup failed | | | | | | |"; break; }
	make_links "$n"
	{
		echo "N=$n mode=$mode"
		echo "devices with I/O in /proc/diskstats: $(awk '$4 + $8 > 0' /proc/diskstats | wc -l)"
		echo "loop devices with I/O: $(awk '$3 ~ /^loop/ && $4 + $8 > 0' /proc/diskstats | wc -l)"
		echo "entries in /dev/disk/by-id: $(ls /dev/disk/by-id | wc -l), wwn-0x: $(ls /dev/disk/by-id | grep -c '^wwn-0x')"
		echo
	} >> env.txt
	for spec in "$@"; do
		label=${spec%%=*} d=${spec#*=}
		f=$work/sa.$label.$n
		rm -f "$f"
		run "$n" "$label" "sadc -S DISK 1 3" "$d/sadc" -S DISK 1 3 "$f"
		run "$n" "$label" "sar -d" "$d/sar" -d -f "$f"
		run "$n" "$label" "sar -d -j id" "$d/sar" -d -j id -f "$f"
		run "$n" "$label" "iostat -x" "$d/iostat" -x
		run "$n" "$label" "iostat -j id" "$d/iostat" -j id
		run "$n" "$label" "iostat -x -j id" "$d/iostat" -x -j id
		if [ "$n" -le 1000 ]; then
			rm -f "$f.1" "$f.3"
			trace "$n" "$label" "sadc -S DISK 1 1" "$d/sadc" -S DISK 1 1 "$f.1"
			trace "$n" "$label" "sadc -S DISK 1 3" "$d/sadc" -S DISK 1 3 "$f.3"
		fi
		if [ "$n" -le 500 ]; then
			trace "$n" "$label" "iostat -x" "$d/iostat" -x
			trace "$n" "$label" "iostat -j id" "$d/iostat" -j id
			trace "$n" "$label" "iostat -x -j id" "$d/iostat" -x -j id
			trace "$n" "$label" "sar -d -j id" "$d/sar" -d -j id -f "$f"
		fi
	done
done
