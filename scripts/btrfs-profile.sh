#!/bin/bash
# Profile "btrfs check --readonly --mode=lowmem" on one generated filesystem with perf,
# time every check stage, and time the original mode on the same image for comparison.
# Run as root (mounts a loop image). Prints markdown for the job summary.
#
# usage: btrfs-profile.sh <case> <n> <bin dir> <out dir>
#   snapshots   n read-only snapshots of a 100-file subvolume (no changes between them)
#   send-multi  n read-only snapshots, one small file written into the subvolume before each
#   reflink     one 4 KiB data extent cloned to n offsets of the same file
#
# env: W (scratch dir, tmpfs), LIMIT (seconds per check), PERF (perf binary),
#      FG (FlameGraph checkout, optional)
set -u
here=$(cd "$(dirname "$0")" && pwd)
case=$1 n=$2 b=$3 out=$4
W=${W:-/mnt/w}
LIMIT=${LIMIT:-900}
PERF=${PERF:-perf}
FG=${FG:-}
img=$W/img
mkdir -p "$out" "$W/mnt"

t0=$(date +%s.%N)
rm -f "$img"; truncate -s 24G "$img"
"$b/mkfs.btrfs" -f "$img" > /dev/null
mount -o loop "$img" "$W/mnt"
case $case in
snapshots|send-multi)
	"$b/btrfs" -q subvolume create "$W/mnt/src"
	python3 "$here/btrfs-gen.py" files 100 "$W/mnt/src"
	mkdir "$W/mnt/snaps"
	mode=snapmany; [ "$case" = send-multi ] && mode=snapchain
	python3 "$here/btrfs-subvols.py" "$mode" "$W/mnt/src" "$W/mnt/snaps" "$n"
	tree=$("$b/btrfs" inspect-internal rootid "$W/mnt/src")
	what="source subvolume $tree" ;;
reflink)
	python3 "$here/btrfs-subvols.py" reflink "$W/mnt/f" "$n"
	tree=5
	what="FS_TREE (holds the file)" ;;
*)
	echo "unknown case $case" >&2; exit 2 ;;
esac
sync; umount "$W/mnt"
made=$(awk -v a="$t0" -v b="$(date +%s.%N)" 'BEGIN { printf "%.1f", b - a }')

# tree_stats <tree>: height, nodes, leaves, items of one tree from dump-tree
tree_stats() {
	"$b/btrfs" inspect-internal dump-tree -t "$1" "$img" 2> /dev/null | awk '
		/^node [0-9]+ level / { nodes++; if ($4 + 1 > h) h = $4 + 1 }
		/^leaf [0-9]+ items / { leaves++; items += $4; if (h < 1) h = 1 }
		END { printf "height %d, %d nodes, %d leaves, %d items", h, nodes, leaves, items }'
}

# run_check <name> <cmd...>: whole run in $out/<name>.time (GNU time), stderr with
# epoch timestamps in $out/<name>.stderr, stdout in $out/<name>.stdout
run_check() {
	local name=$1; shift
	date +%s.%N > "$out/$name.start"
	{ "$@" 2>&1 1> "$out/$name.stdout" | ts '%.s' > "$out/$name.stderr"; }
	date +%s.%N > "$out/$name.end"
}

# stages <name>: "<stage>\t<seconds>" for every "[x/8] ..." line, the time before the
# first one as "open", the last stage running until the process ended
stages() {
	awk -v s="$(cat "$out/$1.start")" -v e="$(cat "$out/$1.end")" '
		{ t = $1; sub(/^[^ ]+ /, "") }
		/^\[[0-9]\/[0-9]\] / { printf "%s\t%.1f\n", label, t - prev; label = $0; prev = t }
		BEGIN { label = "open"; prev = s }
		END { printf "%s\t%.1f\n", label, e - prev }' "$out/$1.stderr"
}

# result <name>: "<wall s> s, exit <rc>, max RSS <MB> MB"
result() {
	awk '/exited with non-zero status/ { rc = $NF } /terminated by signal/ { rc = "signal " $NF }
		/^[0-9.]+ [0-9]+$/ { secs = $1; rss = int($2 / 1024) }
		END { printf "%s s, exit %s, max RSS %s MB", secs, (rc == "" ? 0 : rc), rss }' "$out/$1.time"
}

TIME=(/usr/bin/time -f '%e %M')
run_check lowmem "$PERF" record -q -e cpu-clock -F 499 -g -o "$out/perf.data" -- \
	"${TIME[@]}" -o "$out/lowmem.time" timeout -k 10 "$LIMIT" \
	"$b/btrfs" check --readonly --mode=lowmem "$img"
run_check original "${TIME[@]}" -o "$out/original.time" timeout -k 10 "$LIMIT" \
	"$b/btrfs" check --readonly "$img"

echo "### $case n=$n"
echo
echo "- btrfs-progs: $("$b/btrfs" --version | head -1), CFLAGS -O2 -g -fno-omit-frame-pointer"
echo "- image built in ${made}s; check limit ${LIMIT}s"
echo "- lowmem under perf (cpu-clock, 499 Hz, call graphs): $(result lowmem)"
echo "- original, no perf: $(result original)"
echo "- $what: $(tree_stats "$tree")"
echo "- root tree: $(tree_stats root)"
echo "- extent tree: $(tree_stats extent)"
echo "- extent tree contents: $("$b/btrfs" inspect-internal dump-tree -t extent "$img" 2> /dev/null |
	grep -o -E 'key \([0-9]+ [A-Z_]+|(tree block|shared block|extent data|shared data) backref' |
	sed 's/^key ([0-9]* //' | sort | uniq -c | awk '{ c = $1; $1 = ""; printf "%s%s %d", sep, $0, c; sep = "," }')"
echo
echo "| stage | lowmem s | original s |"
echo "|---|---|---|"
stages lowmem > "$out/lowmem.stages"
stages original > "$out/original.stages"
# rows keyed by "[x/8]": the two modes word some stage lines differently
awk -F '\t' '{ k = substr($1, 1, 5) } NR == FNR { o[k] = $2; next }
	{ printf "| %s | %s | %s |\n", $1, $2, (k in o) ? o[k] : "-"; delete o[k] }
	END { for (k in o) printf "| %s | - | %s |\n", k, o[k] }' "$out/original.stages" "$out/lowmem.stages"
echo
for name in lowmem original; do
	other=$(cut -d' ' -f2- "$out/$name.stderr" | grep -v -E '^\[[0-9]/[0-9]\] |^Opening filesystem|^Checking filesystem on|^UUID:|^\[ perf record' || true)
	if [ -n "$other" ]; then
		echo "<details><summary>$name: $(printf '%s\n' "$other" | wc -l) other stderr lines</summary>"
		echo
		echo '```'
		printf '%s\n' "$other" | head -20
		echo '```'
		echo "</details>"
		echo
	fi
done

P() { "$PERF" report -i "$out/perf.data" --stdio "$@" 2> /dev/null; }
P --no-children --sort dso,sym -g none --percent-limit 0.5 > "$out/report-self.txt"
P --children --sort sym -g none --percent-limit 1 > "$out/report-children.txt"
P --no-children --sort sym -g folded,0.5,callee --max-stack 16 --percent-limit 1 > "$out/report-callers.txt"
P --no-children --percent-limit 1 > "$out/report-no-children-graph.txt"
P --children --percent-limit 3 > "$out/report-children-graph.txt"
if [ -n "$FG" ]; then
	"$PERF" script -i "$out/perf.data" 2> /dev/null | "$FG/stackcollapse-perf.pl" > "$out/folded.txt"
	"$FG/flamegraph.pl" --title "btrfs check lowmem, $case n=$n" "$out/folded.txt" > "$out/flame.svg"
fi
show() {
	echo "<details><summary>$1</summary>"
	echo
	echo '```'
	grep -v -E '^#|^$' "$2" | head -n "$3"
	echo '```'
	echo "</details>"
	echo
}
show "perf: self time per function (top 60 lines)" "$out/report-self.txt" 60
show "perf: time including callees (top 80 lines)" "$out/report-children.txt" 80
show "perf: callers of each function with ≥1% self time (folded, innermost first)" "$out/report-callers.txt" 120
rm -f "$img"
