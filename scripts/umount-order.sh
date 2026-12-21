#!/bin/bash
# Compare the order in which two umount builds walk a mount tree. For every
# seed, build a random tree (umount-order-tree.py) in a private mount
# namespace and run each scenario with --fake -v on the same tree: base,
# head, then base again (the output itself must be stable). Finally umount
# the tree for real with head.
# Run as root: umount-order.sh <base-bindir> <head-bindir> <outdir> <ops> <seed>...
set -u

here=$(dirname "$(readlink -f "$0")")

# run <name> <bindir> <umount args>...
run() {
	local name=$1 bin=$2 s e rc
	shift 2
	s=$(date +%s%N)
	timeout 900 "$bin/umount" "$@" > "$DIR/$name.out" 2>&1; rc=$?
	e=$(date +%s%N)
	echo "$rc $(( (e - s) / 1000000 ))" > "$DIR/$name.rc"
}

# scenario <name> <label> <umount args>...
scenario() {
	local name=$1 label=$2 brc bms hrc hms b2rc b2ms same stable
	shift 2
	run "$name.base" "$BASE" "$@"
	run "$name.head" "$HEAD" "$@"
	run "$name.base2" "$BASE" "$@"
	read -r brc bms < "$DIR/$name.base.rc"
	read -r hrc hms < "$DIR/$name.head.rc"
	read -r b2rc b2ms < "$DIR/$name.base2.rc"

	same=yes
	if [ "$brc" != "$hrc" ] || ! cmp -s "$DIR/$name.base.out" "$DIR/$name.head.out"; then
		same="**NO**"
		echo "$SEED $name" >> "$OUT/mismatch"
		{
			echo "<details><summary>seed $SEED, $name: base exit $brc, head exit $hrc</summary>"
			echo
			echo '```diff'
			diff -u --label base --label head "$DIR/$name.base.out" "$DIR/$name.head.out" | head -40
			echo '```'
			echo "</details>"
			echo
		} >> "$OUT/diffs.md"
	fi
	stable=yes
	if [ "$brc" != "$b2rc" ] || ! cmp -s "$DIR/$name.base.out" "$DIR/$name.base2.out"; then
		stable="**NO**"
		echo "$SEED $name" >> "$OUT/unstable"
	fi
	printf '| %s | %s | `%s` | %s | %s | %s | %s / %s | %s / %s |\n' \
		"$SEED" "$name" "${label/#$ROOT/<root>}" \
		"$(wc -l < "$DIR/$name.base.out")" "$same" "$stable" \
		"$brc" "$hrc" "$bms" "$hms" >> "$OUT/scenarios.md"
}

inner() {
	local ops=$1 img loop sum1 sum2 rc s e left
	DIR=$OUT/seed-$SEED
	mkdir -p "$DIR"
	ROOT=$(mktemp -d /tmp/uo.XXXXXX)
	mount -t tmpfs tmpfs "$ROOT" || exit 1
	img=$(mktemp /tmp/uo-ext2.XXXXXX)
	truncate -s 16M "$img" && mkfs.ext2 -q -F "$img" || exit 1
	loop=$(losetup -f --show "$img") || exit 1

	if ! python3 "$here/umount-order-tree.py" "$ROOT" "$SEED" "$ops" "$loop" "$DIR" \
			> "$DIR/tree.log" 2>&1; then
		echo "$SEED tree" >> "$OUT/failed"
		echo "| $SEED | tree build failed: $(tail -1 "$DIR/tree.log") |" >> "$OUT/trees.md"
		losetup -d "$loop"
		rm -f "$img"
		return
	fi
	. "$DIR/tree.env"
	cat /proc/self/mountinfo > "$DIR/mountinfo.txt"
	sum1=$(md5sum < /proc/self/mountinfo)

	scenario a-root "$ROOT" -R --fake -v "$ROOT"
	if [ -n "$B_DIR" ]; then
		scenario b-dir "$B_DIR" -R --fake -v "$B_DIR"
	else
		echo "$SEED b-dir" >> "$OUT/failed"
	fi
	if [ -n "$C_TGT" ]; then
		scenario c-overmounted "$C_TGT" -R --fake -v "$C_TGT"
	else
		echo "$SEED c-overmounted" >> "$OUT/failed"
	fi
	scenario d-all-targets "$loop" --all-targets --recursive --fake -v "$loop"
	scenario e-lazy "$ROOT" -R --fake -v --lazy "$ROOT"

	sum2=$(md5sum < /proc/self/mountinfo)
	[ "$sum1" = "$sum2" ] || echo "$SEED mountinfo changed by --fake" >> "$OUT/failed"

	s=$(date +%s%N)
	"$HEAD/umount" -R "$ROOT" > "$DIR/real.out" 2>&1; rc=$?
	e=$(date +%s%N)
	left=$(awk -v r="$ROOT" '$5 == r || index($5, r "/") == 1' /proc/self/mountinfo | wc -l)
	printf '%s %s | %d.%03d | %s | %s |\n' "$(cat "$DIR/tree-row.txt")" "$rc" \
		$(( (e - s) / 1000000000 )) $(( (e - s) / 1000000 % 1000 )) "$left" \
		"$([ "$sum1" = "$sum2" ] && echo yes || echo '**NO**')" >> "$OUT/trees.md"

	losetup -d "$loop"
	rm -f "$img"
	rmdir "$ROOT"
}

if [ "${1:-}" = "--inner" ]; then
	BASE=$2 HEAD=$3 OUT=$4 SEED=$5
	inner "$6"
	exit
fi

base=$1 head=$2 out=$3 ops=$4
shift 4
mkdir -p "$out"
for seed in "$@"; do
	unshare -m --propagation private "$0" --inner "$base" "$head" "$out" "$seed" "$ops"
done

{
	echo "### Trees ($ops random mount operations each)"
	echo
	echo "| seed | mountinfo lines | mounts in tree | overmounts (deepest stack) | overmounts with submounts below and above | mounts added by propagation | shared peer groups (members) | slaves | parents whose children are not in ID order in the table (children) | children listed before their parent | ext2 mounts (with submounts / overmounted / over another mount) | random ops ok / failed | real umount -R exit (head) | time (s) | left mounted | mountinfo unchanged by --fake |"
	echo "|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|"
	cat "$out/trees.md"
	echo
	echo "### umount --fake -v output, base vs head on the same tree"
	echo
	echo "base2 is base run again on the same tree."
	echo
	echo "| seed | scenario | target | lines | base = head | base = base2 | exit base / head | ms base / head |"
	echo "|---|---|---|---|---|---|---|---|"
	cat "$out/scenarios.md"
	echo
	if [ -s "$out/diffs.md" ]; then
		echo "### Differences (first 40 lines of each)"
		echo
		cat "$out/diffs.md"
	else
		echo "No differences."
	fi
	if [ -s "$out/unstable" ]; then
		echo
		echo "Unstable base output: $(paste -sd, "$out/unstable")"
	fi
	if [ -s "$out/failed" ]; then
		echo
		echo "Failed: $(paste -sd, "$out/failed")"
	fi
} > "$out/summary.md"
