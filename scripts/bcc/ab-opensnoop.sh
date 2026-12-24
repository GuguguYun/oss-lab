#!/bin/bash
# usage: ab-opensnoop.sh <outdir> <rounds> <label>=<opensnoop binary> ...
# Runs `opensnoop -n probe-cat` from each build while a copy of cat named
# probe-cat opens /etc/hostname 20 times and other processes (ls) open files
# at the same time. Prints one line per run: label, round, exit status,
# probe-cat opens of /etc/hostname reported, other lines, first stderr line.
set -u -f
OUT=$(readlink -f "$1"); ROUNDS=$2; shift 2
mkdir -p "$OUT"
sudo mkdir -p /tmp/bccw && sudo cp /usr/bin/cat /tmp/bccw/probe-cat
printf 'build\tround\trc\tstill_running_at_end\tprobe_cat_hostname_opens\tother_lines\tstderr\n'
for r in $(seq 1 "$ROUNDS"); do
	for spec in "$@"; do
		label=${spec%%=*}; bin=${spec#*=}
		o="$OUT/$label.$r"
		sudo timeout --preserve-status -s INT -k 5 30s \
			python3 -c 'import os,signal,sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.execv(sys.argv[1], sys.argv[1:])' \
			"$bin" -n probe-cat > "$o.out" 2> "$o.err" &
		tpid=$!
		sleep 3
		( for i in $(seq 1 100); do ls /etc /usr/bin > /dev/null; done ) &
		npid=$!
		for i in $(seq 1 20); do /tmp/bccw/probe-cat /etc/hostname > /dev/null; sleep 0.05; done
		wait $npid
		sleep 1
		alive=no
		if kill -0 $tpid 2>/dev/null; then alive=yes; sudo pkill -INT -f "^timeout --preserve-status -s INT -k 5 30s "; fi
		wait $tpid; rc=$?
		hits=$(grep -cE 'probe-cat .*/etc/hostname$' "$o.out")
		other=$(tail -n +2 "$o.out" | grep -vcE 'probe-cat ')
		printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$label" "$r" "$rc" "$alive" "$hits" "$other" "$(head -1 "$o.err" | cut -c1-100)"
	done
done
