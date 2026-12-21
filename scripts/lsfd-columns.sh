#!/bin/bash
# Find columns that make a full lsfd run fail, and the processes behind it.
# Run as root: lsfd-columns.sh <lsfd>
set -u
lsfd=$1

echo "### Columns failing in a full run"
echo
bad=()
for c in $("$lsfd" -H -r | awk '{ print $1 }'); do
	if ! err=$("$lsfd" -r -o "PID,$c" 2>&1 > /dev/null); then
		echo "- \`$c\`: $err"
		bad+=("$c")
	fi
done
[ ${#bad[@]} -eq 0 ] && echo "none"
echo

for c in "${bad[@]}"; do
	echo "### Processes failing with -o $c"
	echo
	echo '```'
	for d in /proc/[0-9]*; do
		p=${d#/proc/}
		if ! err=$("$lsfd" -p "$p" -r -o "PID,$c" 2>&1 > /dev/null); then
			echo "pid $p ($(cat "$d/comm" 2>/dev/null)): $err"
			"$lsfd" -p "$p" -o PID,FD,TYPE,AINODECLASS,NAME 2>&1 | head -40
			for fd in "$d"/fd/*; do
				n=${fd##*/}
				if ! "$lsfd" -p "$p" -r -o "PID,$c" -Q "FD == $n" > /dev/null 2>&1; then
					echo "fd $n fails: $(readlink "$fd")"
					cat "$d/fdinfo/$n" 2>/dev/null
				fi
			done
		fi
	done
	echo '```'
	echo
done

echo "### bpf-link files"
echo
echo '```'
"$lsfd" -o PID,FD,BPF-LINK.ID,BPF-LINK.TYPE,BPF-LINK.TYPE.RAW,BPF-LINK.PROG-ID,NAME \
	-Q 'AINODECLASS == "bpf-link"' 2>&1 | head -40
echo "exit: ${PIPESTATUS[0]}"
echo '```'

echo
echo "### signalfd with an empty mask, io_uring"
echo
echo '```'
python3 "$(dirname "$(readlink -f "$0")")/anon-fds.py" > /tmp/anon-fds.out &
for _ in $(seq 1 30); do [ -s /tmp/anon-fds.out ] && break; sleep 1; done
read -r apid asfd aring < /tmp/anon-fds.out
echo "pid $apid signalfd $asfd io_uring $aring"
for fd in "$asfd" "$aring"; do
	echo "fdinfo $fd:"
	cat "/proc/$apid/fdinfo/$fd" 2>&1
done
"$lsfd" -p "$apid" -o PID,FD,TYPE,SIGNALFD.MASK,IO-URING.NAPI -Q "FD == $asfd || FD == $aring" 2>&1
echo "exit: $?"
kill "$apid"
echo '```'
