#!/bin/bash
# Run mpstat interrupt reports against a /proc/interrupts with many lines.
# mpstat-irq.sh test <label> <mpstat built with -DTEST> <gen dir> <lines> [short]
#   <gen dir>/tests/root1..3 come from mpstat-irq-gen.sh; the binary must
#   have been built with PRE_TESTDIR=<gen dir>.
# mpstat-irq.sh real <label> <mpstat> <fake dir> <lines> [short]
#   bind-mounts <fake dir>/interrupts over /proc/interrupts in a private
#   mount namespace.
# "short" runs fewer commands. Prints one markdown table row per command;
# details go to details.txt.
set -u

mode=$1 label=$2 bin=$3 dir=$4 lines=$5 short=${6:-}
here=$(dirname "$(readlink -f "$0")")
export ASAN_OPTIONS=detect_leaks=0 LIBC_FATAL_STDERR_=1

cmds=(
	"-I CPU"
	"-I CPU 1 2"
	"-I SCPU 1 2"
	"-I ALL 1 2"
	"-A 1 2"
	"-I SUM 1 2"
	"-o JSON -I CPU 1 2"
	"-o JSON -I ALL 1 2"
)
if [ -n "$short" ]; then
	cmds=("-I CPU" "-I CPU 1 2" "-A 1 2" "-o JSON -I CPU 1 2")
fi

for cmd in "${cmds[@]}"; do
	out=$PWD/run.out err=$PWD/run.err
	if [ "$mode" = test ]; then
		(cd "$dir" && rm -f tests/root && ln -s "$dir/tests/root1" tests/root &&
			LC_ALL=C TZ=GMT timeout 120 "$bin" $cmd > "$out" 2> "$err")
		rc=$?
	else
		sudo env ASAN_OPTIONS="$ASAN_OPTIONS" LIBC_FATAL_STDERR_=1 LC_ALL=C \
			unshare -m --propagation private sh -c \
			'mount --bind "$1/interrupts" /proc/interrupts && shift && exec timeout 120 "$@"' \
			sh "$dir" "$bin" $cmd > "$out" 2> "$err"
		rc=$?
	fi

	fault=$(grep -m1 -oE 'ERROR: AddressSanitizer: [a-z-]+|stack smashing detected|Segmentation fault|Aborted|buffer overflow detected' "$err" || true)
	[ -z "$fault" ] && fault=none
	# First stack frame in an irqcpu function: "<function> <file:line>"
	frame=$(grep -m1 -E ' in [a-z_]*irqcpu[a-z_]* ' "$err" |
		sed -E 's/.* in ([a-z_]+) ([^ ]*).*/\1 \2/; s| [^ ]*/| |' || true)
	# Widest table: number of "<name>/s" columns on one header line
	cols=$(awk '{ n = gsub(/\/s/, "&"); if (n > m) m = n } END { print m + 0 }' "$out")
	json=-
	case "$cmd" in
	*JSON*)
		json=$(python3 "$here/mpstat-irq-json.py" "$out" 2>&1 | tail -1)
		;;
	esac
	printf '| %s | %s | `%s` | %s | %s %s | %s | %s | %s |\n' "$label" "$lines" "$cmd" "$rc" \
		"$fault" "$frame" "$(wc -l < "$out")" "$cols" "$json"
	{
		echo "== $label, $lines lines: mpstat $cmd (exit $rc)"
		head -40 "$err"
	} >> details.txt
done
