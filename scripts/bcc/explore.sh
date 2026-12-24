#!/bin/bash
# usage: explore.sh <bindir> <outdir> [case-regex]
# Runs each libbpf-tools tool from <bindir> as root while a known workload
# (scripts/bcc/wl.py) runs, and keeps stdout, stderr, exit status and any
# sanitizer report per case under <outdir>/<case>/.  Summary: <outdir>/summary.tsv
set -u
BIN=$(readlink -f "$1"); OUT=$(readlink -f "$2"); FILTER=${3:-}
LAB=$(cd "$(dirname "$0")" && pwd)
WL="python3 $LAB/wl.py"
export WL_DIR=/tmp/bccw
mkdir -p "$OUT"
sudo mkdir -p $WL_DIR
printf 'case\thow\trc\tsecs\tout_lines\terr_lines\tsan\tfirst_err\n' > "$OUT/summary.tsv"

# case name | tool and args | workload names (wl.py) | extra seconds the tool runs after the workload
CASES=$(cat <<'EOF'
execsnoop|execsnoop|exec|1
execsnoop-x|execsnoop -x|exec|1
execsnoop-q-U-T|execsnoop -q -U -T|exec|1
execsnoop-n|execsnoop -n probe-arg-1|exec|1
execsnoop-l|execsnoop -l second|exec|1
exitsnoop|exitsnoop|exit|1
exitsnoop-x|exitsnoop -x|exit|1
exitsnoop-T|exitsnoop -T|exit|1
opensnoop|opensnoop|open|1
opensnoop-x|opensnoop -x|open|1
opensnoop-e-F|opensnoop -e -F -U|open|1
opensnoop-n|opensnoop -n python3|open|1
statsnoop|statsnoop|stat|1
statsnoop-x|statsnoop -x|stat|1
filelife|filelife|filelife|1
sigsnoop|sigsnoop|signal|1
sigsnoop-n-x|sigsnoop -n -x|signal|1
sigsnoop-k|sigsnoop -k|signal|1
killsnoop|killsnoop|signal|1
mountsnoop|mountsnoop|mount|1
syncsnoop|syncsnoop|sync|1
bindsnoop|bindsnoop|tcp|1
solisten|solisten|tcp|1
tcpconnect|tcpconnect|tcp|1
tcpconnect-c|tcpconnect -c|tcp|1
tcpconnlat|tcpconnlat|tcp|1
tcplife|tcplife -w|tcp|1
tcpstates|tcpstates|tcp|1
tcptracer|tcptracer|tcp|1
tcptop|tcptop -C 1 9|tcp|0
tcprtt|tcprtt -d 9|tcp|0
tcppktlat|tcppktlat|tcp|1
tcpsynbl|tcpsynbl 1 9|tcp|0
gethostlatency|gethostlatency|dns|1
capable|capable|caps|1
biolatency|biolatency 1 9|bio|0
biolatency-D-F|biolatency -D -F 1 9|bio|0
biosnoop|biosnoop|bio|1
biopattern|biopattern 1 9|bio|0
biostacks|biostacks|bio|1
biotop|biotop -C 1 9|bio|0
bitesize|bitesize 1 9|bio|0
cachestat|cachestat 1 9|file|0
vfsstat|vfsstat 1 9|file|0
filetop|filetop -C 1 9|file|0
fsslower|fsslower -t ext4 -m 0|file|1
ext4slower|ext4slower 0|file|1
fsdist|fsdist -t ext4 1 9|file|0
ext4dist|ext4dist 1 9|file|0
readahead|readahead -d 9|readahead|0
syscount|syscount -d 9|syscalls|0
syscount-L-P|syscount -L -P -d 9|syscalls|0
syscount-x|syscount -x -d 9|syscalls|0
funclatency|funclatency -u do_nanosleep -d 9|sleep|0
funclatency-m|funclatency -m vfs_fsync_range -d 9|sync|0
runqlat|runqlat 1 9|sleep|0
runqlen|runqlen 1 9|cpu|0
runqslower|runqslower 1000|cpu|1
cpudist|cpudist 1 9|sleep|0
cpudist-O|cpudist -O -P 1 9|sleep|0
offcputime|offcputime 9|sleep|0
wakeuptime|wakeuptime 9|sleep|0
profile|profile -F 99 9|cpu|0
profile-f|profile -f -F 49 9|cpu|0
hardirqs|hardirqs 1 9|bio|0
softirqs|softirqs 1 9|tcp|0
softirqslower|softirqslower 100|tcp|1
klockstat|klockstat -d 9|file|0
futexctn|futexctn 1 9|futex|0
memleak|memleak -c /tmp/bccw/leaker 2 6|none|0
oomkill|oomkill|oom|1
drsnoop|drsnoop -d 9|file|0
slabratetop|slabratetop -C 1 9|file|0
numamove|numamove|none|3
llcstat|llcstat 9|cpu|0
cpufreq|cpufreq -d 9|cpu|0
mdflush|mdflush|md|1
ksnoop|ksnoop trace do_sys_openat2|open|1
EOF
)

run_case() {
	local name=$1 cmd=$2 wl=$3 tail=$4
	local d="$OUT/$name"; mkdir -p "$d"
	local tool=${cmd%% *} args=""
	[[ "$cmd" == *" "* ]] && args=${cmd#* }
	if [ ! -x "$BIN/$tool" ]; then
		printf '%s\tmissing\t-\t0\t0\t0\t0\t-\n' "$name" >> "$OUT/summary.tsv"; return
	fi
	local total=16
	local start=$(date +%s.%N)
	# SIGINT is ignored in background jobs of a non-interactive shell; reset it before exec.
	sudo env ASAN_OPTIONS="detect_leaks=0:halt_on_error=0:log_path=$d/asan" \
		UBSAN_OPTIONS="print_stacktrace=1:halt_on_error=0:log_path=$d/ubsan" \
		timeout --preserve-status -s INT -k 5 ${total}s \
		python3 -c 'import os,signal,sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.execv(sys.argv[1], sys.argv[1:])' \
		"$BIN/$tool" $args > "$d/out" 2> "$d/err" &
	local tpid=$!
	sleep 3
	if [ "$wl" != none ]; then sudo -E env WL_DIR=$WL_DIR $WL $wl > "$d/wl" 2>&1; fi
	sleep "$tail"
	local how=self
	# interval tools stop by themselves; others get SIGINT, as from Ctrl-C
	if [ "$tail" != 0 ] && kill -0 $tpid 2>/dev/null; then
		how=int
		sudo pkill -INT -f "^$BIN/$tool( |\$)"
	fi
	wait $tpid; local rc=$?
	[ $rc = 137 ] && how=killed
	local secs=$(echo "$(date +%s.%N) - $start" | bc)
	local san=0
	ls "$d"/asan.* "$d"/ubsan.* >/dev/null 2>&1 && san=$(cat "$d"/asan.* "$d"/ubsan.* 2>/dev/null | grep -cE 'ERROR: AddressSanitizer|runtime error:')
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
