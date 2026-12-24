#!/bin/bash
# usage: ab-filelife.sh <outdir> <rounds> <label>=<command> ...
# Runs each command (a filelife / filegone build) as root while wl.py
# "lifecycle" creates, renames and deletes files with known lifetimes, and
# keeps the output per round.  ab-filelife.py turns the outputs into a table.
set -u -f
OUT=$(readlink -f "$1"); ROUNDS=$2; shift 2
LAB=$(cd "$(dirname "$0")" && pwd)
export WL_DIR=/tmp/bccw
sudo mkdir -p $WL_DIR; mkdir -p "$OUT"
for r in $(seq 1 "$ROUNDS"); do
	for spec in "$@"; do
		label=${spec%%=*}; cmd=${spec#*=}
		case "$cmd" in *.py*|*/tools/*) warm=8 ;; *) warm=3 ;; esac
		sudo timeout --preserve-status -s INT -k 5 40s \
			python3 -c 'import os,signal,sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.execvp(sys.argv[1], sys.argv[1:])' \
			$cmd > "$OUT/$label.$r.out" 2> "$OUT/$label.$r.err" &
		tpid=$!
		sleep $warm
		sudo env WL_DIR=$WL_DIR python3 "$LAB/wl.py" lifecycle > "$OUT/$label.$r.truth" 2>&1
		sleep 1
		sudo pkill -INT -f "^timeout --preserve-status -s INT -k 5 40s "
		wait $tpid; echo "$?" > "$OUT/$label.$r.rc"
	done
done
sudo chmod -R a+rX "$OUT"
