#!/bin/bash
# Replay sessions whose ttyout ends before the timing file does, with
# sudoreplay from a base and a head tree, under valgrind.
# usage: sudo-replay-eof-ab.sh <base build dir> <head build dir> <out dir> [novg]
# With "novg" the replays run without valgrind.
# Prints markdown table rows; full logs go to <out>.
set -u
base=$1 head=$2 out=$3 mode=${4:-vg}
mkdir -p "$out/sessions"

# mk NAME TTYOUT_BYTES TIMING_BYTES plain|gz
mk() {
	local d="$out/sessions/$1"
	mkdir -p "$d"
	printf '1750000000:alice:root::/dev/pts/1:24:80\n/home/alice\n/bin/ls -l\n' > "$d/log"
	head -c "$2" /dev/zero | tr '\0' x > "$d/ttyout"
	printf '4 0.000001 %s\n' "$3" > "$d/timing"
	if [ "$4" = gz ]; then
		gzip -n "$d/ttyout" && mv "$d/ttyout.gz" "$d/ttyout"
	fi
}
mk full 100 100 plain
mk short 50 100 plain
mk empty 0 100 plain
mk full-gz 100 100 gz
mk short-gz 50 100 gz

echo "| session | build | exit | valgrind errors | stdout bytes | stderr |"
echo "|---|---|---|---|---|---|"
for s in full short empty full-gz short-gz; do
	for v in base head; do
		if [ $v = base ]; then b=$base; else b=$head; fi
		tag=$s-$v
		vg=()
		[ "$mode" = vg ] && vg=(valgrind -q --error-exitcode=99 --track-origins=yes --log-file="$out/$tag.vg")
		: > "$out/$tag.vg"
		"${vg[@]}" "$b/plugins/sudoers/sudoreplay" -m 0 "$out/sessions/$s" \
			< /dev/null > "$out/$tag.out" 2> "$out/$tag.err"
		rc=$?
		[ $rc -gt 128 ] && rc="$rc (signal $((rc - 128)))"
		errs=$(grep -c 'Use of uninitialised\|Conditional jump or move depends on uninitialised\|Invalid read' "$out/$tag.vg")
		echo "| $s | $v | $rc | $errs | $(wc -c < "$out/$tag.out") | \`$(head -1 "$out/$tag.err" | sed "s|$out/sessions/||" | cut -c1-120 | tr '|' ' ')\` |"
	done
done
