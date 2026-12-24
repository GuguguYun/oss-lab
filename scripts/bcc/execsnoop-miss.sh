#!/bin/bash
# usage: execsnoop-miss.sh <execsnoop binary> <bpftool> <rounds>
# Runs execsnoop while a python3 process spawns 25 known execs, then reads the
# run count and recursion-miss count of execsnoop's BPF programs (bpftool prog
# show, with kernel.bpf_stats_enabled=1) before stopping it.
set -u
BIN=$1; BPFTOOL=$2; ROUNDS=$3
LAB=$(cd "$(dirname "$0")" && pwd)
sudo sysctl -q kernel.bpf_stats_enabled=1
sudo mkdir -p /tmp/bccw
printf 'round\techo_lines_seen(of 20)\tall_lines\tprogs(name run_cnt misses)\n'
for r in $(seq 1 "$ROUNDS"); do
	o=/tmp/execsnoop-miss.$r
	sudo timeout -s INT -k 5 30s "$BIN" > $o.out 2> $o.err &
	sleep 3
	sudo env WL_DIR=/tmp/bccw python3 "$LAB/wl.py" exec > /dev/null 2>&1
	sleep 1
	progs=$(sudo "$BPFTOOL" prog show -j | python3 -c '
import json,sys
for p in json.load(sys.stdin):
    # the bootstrap bpftool has no "pids"; execsnoop's programs are tracepoint__syscalls__sys_*_exec*
    if any(x.get("comm") == "execsnoop" for x in p.get("pids", [])) or p.get("name", "").startswith("tracepoint__sy"):
        print("%s run_cnt=%s misses=%s" % (p.get("name"), p.get("run_cnt","?"), p.get("recursion_misses",0)), end="; ")')
	sudo pkill -INT -x execsnoop; wait
	printf '%s\t%s\t%s\t%s\n' "$r" "$(grep -c 'probe-arg-' $o.out)" "$(wc -l < $o.out)" "$progs"
done
