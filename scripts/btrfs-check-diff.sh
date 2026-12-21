#!/bin/bash
# Run btrfs check of two builds over the btrfs-progs test images and diff the output:
# read-only check, --repair --force on a copy, then a read-only check of the repaired copy.
#
# usage: btrfs-check-diff.sh <base build dir> <head build dir> <out dir> <image dir>...
#   images: *.img / *.img.xz (btrfs-image dumps, restored with the base btrfs-image),
#   *.raw / *.raw.xz; one table row per image on stdout, diffs saved in <out dir>.
# env: W (scratch dir), LIMIT (seconds per command), ARGS (extra check options, e.g. --mode=lowmem)
set -u
base=$1 head=$2 out=$3; shift 3
W=${W:-/mnt/w}
LIMIT=${LIMIT:-120}
read -ra args <<< "${ARGS:-}"
mkdir -p "$out" "$W/bin-base" "$W/bin-head"
cp "$base/btrfs" "$W/bin-base/btrfs"
cp "$head/btrfs" "$W/bin-head/btrfs"

# backtraces print code addresses, which differ between the builds
norm() { sed -E '/\[0x[0-9a-f]+\]$/ { s/\+0x[0-9a-f]+\)/+OFF)/; s/\[0x[0-9a-f]+\]$/[ADDR]/ }' "$1"; }

# run <side> <file> <args...>: from the side's bin dir, so paths in the output match
run() {
	local side=$1 file=$2; shift 2
	(cd "$W/bin-$side" && timeout -k 5 "$LIMIT" ./btrfs "$@") > "$file" 2>&1
	echo "exit $?" >> "$file"
}

total=0 differ=0
for img in $(find "$@" \( -iname '*.img' -o -iname '*.img.xz' -o -iname '*.raw' -o -iname '*.raw.xz' \) | sort); do
	name=${img#"$base"/tests/}
	rm -f "$W/orig" "$W/img" "$W/dump"
	case $img in
	*.img.xz) xz -dc "$img" > "$W/dump" && "$base/btrfs-image" -r "$W/dump" "$W/orig" > /dev/null 2>&1 ;;
	*.img) "$base/btrfs-image" -r "$img" "$W/orig" > /dev/null 2>&1 ;;
	*.raw.xz) xz -dc "$img" > "$W/orig" ;;
	*.raw) cp --sparse=always "$img" "$W/orig" ;;
	esac
	if [ $? != 0 ] || [ ! -s "$W/orig" ]; then
		echo "| $name | - | - | - | could not restore |"
		continue
	fi
	total=$((total + 1))
	for side in base head; do
		cp --sparse=always "$W/orig" "$W/img"
		run $side "$W/$side.ro" check "${args[@]}" --readonly "$W/img"
		run $side "$W/$side.repair" check "${args[@]}" --repair --force "$W/img"
		run $side "$W/$side.after" check "${args[@]}" --readonly "$W/img"
	done
	cells=() bad=0
	for step in ro repair after; do
		if diff -u <(norm "$W/base.$step") <(norm "$W/head.$step") > "$W/diff"; then
			cells+=("same ($(tail -1 "$W/base.$step" | cut -d' ' -f2))")
		else
			cells+=("**DIFF**"); bad=1
			safe=$(printf '%s' "$name" | tr '/' '_')
			cp "$W/diff" "$out/$safe.$step.diff"
		fi
	done
	[ $bad = 1 ] && differ=$((differ + 1))
	echo "| $name | ${cells[0]} | ${cells[1]} | ${cells[2]} | $(wc -l < "$W/base.ro") lines |"
done
echo
echo "images: $total, with any difference: $differ"
