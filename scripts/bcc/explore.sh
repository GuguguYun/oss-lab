#!/bin/bash
# usage: [CASES_FILE=cases-py.txt] [WARM=secs] explore.sh <bindir> <outdir> [case-regex]
# Runs each libbpf-tools tool from <bindir> as root while a known workload
# (scripts/bcc/wl.py) runs, and keeps stdout, stderr, exit status and any
# sanitizer report per case under <outdir>/<case>/.  Summary: <outdir>/summary.tsv
set -u -f
BIN=$(readlink -f "$1"); OUT=$(readlink -f "$2"); FILTER=${3:-}
LAB=$(cd "$(dirname "$0")" && pwd)
WL="python3 $LAB/wl.py"
export WL_DIR=/tmp/bccw
mkdir -p "$OUT"
sudo mkdir -p $WL_DIR
printf 'case\thow\trc\tsecs\tout_lines\terr_lines\tsan\tfirst_err\n' > "$OUT/summary.tsv"

# case name | tool and args | workload names (wl.py) | extra seconds the tool runs after the workload
CASES=$(grep -v "^#" "${CASES_FILE:-$LAB/cases-libbpf.txt}")
WARM=${WARM:-3}

run_case() {
	local name=$1 cmd=$2 wl=$3 tail=$4
	local d="$OUT/$name"; mkdir -p "$d"
	local tool=${cmd%% *} args=""
	[[ "$cmd" == *" "* ]] && args=${cmd#* }
	if [ ! -x "$BIN/$tool" ]; then
		printf '%s\tmissing\t-\t0\t0\t0\t0\t-\n' "$name" >> "$OUT/summary.tsv"; return
	fi
	local total=$((WARM + 13))
	local start=$(date +%s.%N)
	# SIGINT is ignored in background jobs of a non-interactive shell; reset it before exec.
	sudo env ASAN_OPTIONS="detect_leaks=0:halt_on_error=0:log_path=$d/asan" \
		UBSAN_OPTIONS="print_stacktrace=1:halt_on_error=0:log_path=$d/ubsan" \
		timeout --preserve-status -s INT -k 5 ${total}s \
		python3 -c 'import os,signal,sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.execv(sys.argv[1], sys.argv[1:])' \
		"$BIN/$tool" $args > "$d/out" 2> "$d/err" &
	local tpid=$!
	sleep $WARM
	if [ "$wl" != none ]; then sudo -E env WL_DIR=$WL_DIR $WL $wl > "$d/wl" 2>&1; fi
	sleep "$tail"
	local how=self
	# interval tools stop by themselves; others get SIGINT, as from Ctrl-C
	if [ "$tail" != 0 ] && kill -0 $tpid 2>/dev/null; then
		how=int
		# timeout(1) passes the signal on to the tool (a binary, or a script run by its interpreter)
		sudo pkill -INT -f "^timeout --preserve-status -s INT -k 5 ${total}s "
	fi
	wait $tpid; local rc=$?
	[ $rc = 137 ] && how=killed
	local secs=$(echo "$(date +%s.%N) - $start" | bc)
	local san=0
	local logs=$(find "$d" -maxdepth 1 \( -name 'asan.*' -o -name 'ubsan.*' \))
	[ -n "$logs" ] && san=$(cat $logs | grep -cE 'ERROR: AddressSanitizer|runtime error:')
	san=$((san + $(grep -cE 'ERROR: AddressSanitizer|runtime error:' "$d/err")))
	local fe=$(grep -vE '^\s*$' "$d/err" | grep -vE '^libbpf: ' | head -1 | tr '\t' ' ' | cut -c1-150)
	printf '%s\t%s\t%s\t%.1f\t%s\t%s\t%s\t%s\n' "$name" "$how" "$rc" "$secs" "$(wc -l < "$d/out")" "$(wc -l < "$d/err")" "$san" "${fe:--}" >> "$OUT/summary.tsv"
}

while IFS='|' read -r name cmd wl tail; do
	[ -z "$name" ] && continue
	if [ -n "$FILTER" ] && ! [[ "$name" =~ $FILTER ]]; then continue; fi
	run_case "$name" "$cmd" "$wl" "$tail"
	echo "done $name"
done <<< "$CASES"
sudo chmod -R a+rX "$OUT"
