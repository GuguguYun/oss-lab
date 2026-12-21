#!/bin/bash
# Compare the order in which two umount builds walk a mount tree. For every
# seed, build a random tree (umount-order-tree.py) in a private mount
# namespace and run each scenario with --fake -v on the same tree: base,
# head, then base again (the output itself must be stable), and head once
# more under strace to count the mountinfo reads. Then umount the tree for
# real with head, and build the same tree again in a new namespace and
# umount it for real with base.
# Run as root: umount-order.sh <base-bindir> <head-bindir> <outdir> <ops> <seed>...
# UMOUNT_REAL_OPTS are the options of the real umount (default -R).
set -u

REAL_OPTS=${UMOUNT_REAL_OPTS:--R}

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
	local name=$1 label=$2 brc bms hrc hms b2rc b2ms same stable reads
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

	timeout 900 strace -f -qq --seccomp-bpf -e trace=open,openat -o "$DIR/$name.strace" \
		"$HEAD/umount" "$@" > /dev/null 2>&1
	reads=$(grep -c '/proc/self/mountinfo"' "$DIR/$name.strace")
	gzip -f "$DIR/$name.strace"

	printf '| %s | %s | `%s` | %s | %s | %s | %s / %s | %s / %s | %s |\n' \
		"$SEED" "$name" "${label/#$ROOT/<root>}" \
		"$(wc -l < "$DIR/$name.base.out")" "$same" "$stable" \
		"$brc" "$hrc" "$bms" "$hms" "$reads" >> "$OUT/scenarios.md"
}

# real <side> <bindir>: umount the tree for real, "<exit> <ms> <left>" to
# real.<side>.rc, output with the paths normalized to real.<side>.out
real() {
	local side=$1 bin=$2 s e rc left
	s=$(date +%s%N)
	"$bin/umount" $REAL_OPTS "$ROOT" > "$DIR/real.$side.raw" 2>&1; rc=$?
	e=$(date +%s%N)
	left=$(awk -v r="$ROOT" '$5 == r || index($5, r "/") == 1' /proc/self/mountinfo | wc -l)
	echo "$rc $(( (e - s) / 1000000 )) $left" > "$DIR/real.$side.rc"
	sed -e "s|$ROOT|<root>|g" -e "s|$LOOP\b|<loop>|g" "$DIR/real.$side.raw" > "$DIR/real.$side.out"
}

# inner <ops> <mode>: build the tree in this namespace, then for "fake" run
# the scenarios and umount for real with head, for "base" umount for real
# with base
inner() {
	local ops=$1 mode=$2 img sum1 sum2
	DIR=$OUT/seed-$SEED
	[ "$mode" = base ] && DIR=$DIR/base-real
	mkdir -p "$DIR"
	ROOT=$(mktemp -d /tmp/uo.XXXXXX)
	mount -t tmpfs tmpfs "$ROOT" || exit 1
	img=$(mktemp /tmp/uo-ext2.XXXXXX)
	truncate -s 16M "$img" && mkfs.ext2 -q -F "$img" || exit 1
	LOOP=$(losetup -f --show "$img") || exit 1

	if ! python3 "$here/umount-order-tree.py" "$ROOT" "$SEED" "$ops" "$LOOP" "$DIR" \
			> "$DIR/tree.log" 2>&1; then
		echo "$SEED $mode tree" >> "$OUT/failed"
		[ "$mode" = fake ] &&
			echo "| $SEED | tree build failed: $(tail -1 "$DIR/tree.log") |" >> "$OUT/trees.md"
		losetup -d "$LOOP"
		rm -f "$img"
		return
	fi

	if [ "$mode" = fake ]; then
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
		scenario d-all-targets "$LOOP" --all-targets --recursive --fake -v "$LOOP"
		scenario e-lazy "$ROOT" -R --fake -v --lazy "$ROOT"

		sum2=$(md5sum < /proc/self/mountinfo)
		[ "$sum1" = "$sum2" ] || echo "$SEED mountinfo changed by --fake" >> "$OUT/failed"
		printf '%s %s |\n' "$(cat "$DIR/tree-row.txt")" \
			"$([ "$sum1" = "$sum2" ] && echo yes || echo '**NO**')" >> "$OUT/trees.md"
		real head "$HEAD"
	else
		real base "$BASE"
	fi

	losetup -d "$LOOP"
	rm -f "$img"
	rmdir "$ROOT" 2>/dev/null	# busy when the real umount left mounts
}

# real_row <seed>: compare the real umount of head and of base
real_row() {
	local d=$OUT/seed-$1 hrc hms hleft brc bms bleft tree out
	[ -f "$d/real.head.rc" ] && [ -f "$d/base-real/real.base.rc" ] || return
	read -r hrc hms hleft < "$d/real.head.rc"
	read -r brc bms bleft < "$d/base-real/real.base.rc"
	tree=yes
	if ! cmp -s "$d/tree.sig" "$d/base-real/tree.sig"; then
		tree="**NO**"
		echo "$1 rebuilt tree differs" >> "$OUT/failed"
	fi
	out=yes
	if [ "$hrc" != "$brc" ] || [ "$hleft" != "$bleft" ] ||
			! cmp -s "$d/real.head.out" "$d/base-real/real.base.out"; then
		out="**NO**"
		[ "$tree" = yes ] && echo "$1 real" >> "$OUT/mismatch"
	fi
	printf '| %s | %s | %s / %s | %s / %s | %s / %s | %s | `%s` |\n' "$1" "$tree" \
		"$hrc" "$brc" "$hms" "$bms" "$hleft" "$bleft" "$out" \
		"$(head -1 "$d/real.head.out")" >> "$OUT/real.md"
}

if [ "${1:-}" = "--inner" ]; then
	BASE=$2 HEAD=$3 OUT=$4 SEED=$5
	inner "$6" "$7"
	exit
fi

base=$1 head=$2 out=$3 ops=$4
OUT=$out
shift 4
mkdir -p "$out"
for seed in "$@"; do
	unshare -m --propagation private "$0" --inner "$base" "$head" "$out" "$seed" "$ops" fake
	unshare -m --propagation private "$0" --inner "$base" "$head" "$out" "$seed" "$ops" base
	real_row "$seed"
done

{
	echo "### Trees ($ops random mount operations each)"
	echo
	echo "| seed | mountinfo lines | mounts in tree | overmounts (deepest stack) | overmounts with submounts below and above | mounts added by propagation | shared peer groups (members) | slaves | parents whose children are not in ID order in the table (children) | children listed before their parent | ext2 mounts (with submounts / overmounted / over another mount) | random ops ok / failed | mountinfo unchanged by --fake |"
	echo "|---|---|---|---|---|---|---|---|---|---|---|---|---|"
	cat "$out/trees.md"
	echo
	echo "### umount --fake -v output, base vs head on the same tree"
	echo
	echo "base2 is base run again on the same tree. The last column counts the opens of /proc/self/mountinfo in one more head run (strace)."
	echo
	echo "| seed | scenario | target | lines | base = head | base = base2 | exit base / head | ms base / head | mountinfo reads (head) |"
	echo "|---|---|---|---|---|---|---|---|---|"
	cat "$out/scenarios.md"
	echo
	echo "### Real umount $REAL_OPTS of the root"
	echo
	echo "head umounts the tree above; base umounts the same tree built again with the same seed in a new namespace (same tree = equal mountinfo without mount IDs). umount -R stops at the first failed umount."
	echo
	echo "| seed | same tree | exit head / base | ms head / base | left mounted head / base | same output | first message (head) |"
	echo "|---|---|---|---|---|---|---|"
	cat "$out/real.md"
	echo
	if [ -s "$out/diffs.md" ]; then
		echo "### Differences (first 40 lines of each)"
		echo
		cat "$out/diffs.md"
	else
		echo "No differences in the --fake output."
	fi
	if [ -s "$out/mismatch" ]; then
		echo
		echo "Mismatch: $(paste -sd, "$out/mismatch")"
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
