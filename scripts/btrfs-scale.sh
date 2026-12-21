#!/bin/bash
# btrfs-progs at scale: time each command on generated data, one table row per run.
# Run as root (mounts loop images).
#
# usage: btrfs-scale.sh <test> "<sizes>" <side>=<bin dir> ...
#   the first side also builds the shared data (images made by kernel tests,
#   ext4 images for convert); every side runs the timed commands itself.
#
# env: W (scratch dir, tmpfs), LOGDIR (stderr of runs that complained),
#      LIMIT (seconds per command; a side that hits it skips bigger sizes of that step)
set -u
here=$(cd "$(dirname "$0")" && pwd)
test=$1; sizes=$2; shift 2
sides=(); declare -A bin
for s in "$@"; do sides+=("${s%%=*}"); bin[${s%%=*}]=${s#*=}; done
first=${sides[0]}
W=${W:-/mnt/w}
LOGDIR=${LOGDIR:-$PWD/logs}
LIMIT=${LIMIT:-900}
mkdir -p "$LOGDIR" "$W/mnt" "$W/dst"
declare -A skip
ulimit -s 1000000

row() { printf '| %s | %s | %s | %s | %s | %s | %s | %s |\n' "$test" "$@"; }

# t <step> <side> <n> <cmd...>: time one command, print a row; stdout goes to $T_OUT
t() {
	local step=$1 side=$2 n=$3; shift 3
	local out=${T_OUT:-/dev/null}
	if [ -n "${skip[$step/$side]:-}" ]; then
		row "$step" "$n" "$side" - - - "skipped: hit ${LIMIT}s at a smaller size"
		return 99
	fi
	/usr/bin/time -f '%e %M' -o "$W/time" timeout -k 10 "$LIMIT" "$@" > "$out" 2> "$W/stderr"
	local rc=$? secs rss note=""
	read -r secs rss < <(tail -n 1 "$W/time")
	rss=${rss:-0}
	case $rc in 124|137) skip[$step/$side]=1; note="timeout" ;; esac
	if [ $rc != 0 ] || grep -q -i -E 'error|warning|abort|assert|segmentation|bug|leak|mismatch|corrupt' "$W/stderr"; then
		head -c 65536 "$W/stderr" > "$LOGDIR/$test-$step-$side-$n.err"
		note="$note $(grep -i -m1 -E 'error|warning|abort|assert|segmentation|bug|leak|mismatch|corrupt' "$W/stderr" ||
			grep -m1 . "$W/stderr")"
		note=$(printf '%s' "$note" | tr '|\n' '/ ' | cut -c1-160)
	fi
	row "$step" "$n" "$side" "$secs" "$((rss / 1024))" "$rc" "$note"
	return $rc
}

note() { row "$1" "$2" "$3" - - - "$4"; }

# same <step> <n> <btrfs args...>: run btrfs on every side, note whether stdout is byte for byte
# the same (sha256, size, longest line); for n <= 12 the outputs are kept in LOGDIR
same() {
	local step=$1 n=$2 side h ref="" res=same sums=""; shift 2
	for side in "${sides[@]}"; do
		"${bin[$side]}/btrfs" "$@" > "$W/same-$side" 2> /dev/null
		h=$(sha256sum < "$W/same-$side" | cut -c1-16)
		[ -z "$ref" ] && ref=$h
		[ "$h" = "$ref" ] || res=DIFFERENT
		sums="$sums $side=$h $(wc -c < "$W/same-$side")B/$(awk '{ if (length > m) m = length } END { print m + 0 }' "$W/same-$side")w"
		[ "$n" -le 12 ] && cp "$W/same-$side" "$LOGDIR/$test-$step-$side-$n.txt"
	done
	note "$step" "$n" all "$res:$sums"
}

newimg() { rm -f "$1"; truncate -s "${IMGSIZE:-24G}" "$1"; }

# sha256 over the names and contents of all regular files below $1
treehash() { (cd "$1" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum | sha256sum | cut -c1-16); }

# restore $W/img to $W/restore on every side, compare file $2 with the source sha256 $3
restore_file_steps() {
	local n=$1 f=$2 want=$3
	"${bin[$first]}/btrfs" inspect-internal dump-tree -t 5 "$W/img" > "$W/tree"
	note layout "$n" all "$(grep -c 'EXTENT_DATA' "$W/tree") file extent items, $(grep 'extent data disk byte' "$W/tree" | awk '{print $5}' | sort -u | wc -l) disk extents, source sha256 ${want:0:16}"
	rm -f "$W/tree"
	for side in "${sides[@]}"; do
		local b=${bin[$side]} got
		rm -rf "$W/restore"; mkdir "$W/restore"
		if t restore "$side" "$n" "$b/btrfs" restore "$W/img" "$W/restore"; then
			got=$(sha256sum < "$W/restore/$f" | cut -d' ' -f1)
			if [ "$got" = "$want" ]; then note restore-content "$n" "$side" "sha256 ${got:0:16}, same as source"
			else note restore-content "$n" "$side" "MISMATCH: sha256 ${got:0:16}, source ${want:0:16}"; fi
		fi
		rm -rf "$W/restore"
		t check "$side" "$n" "$b/btrfs" check --readonly "$W/img"
	done
}

# read-only commands on an unmounted image, then on the mounted image
image_steps() {
	local n=$1 side=$2 img=$3 b=${bin[$2]}
	t check "$side" "$n" "$b/btrfs" check --readonly "$img"
	t check-lowmem "$side" "$n" "$b/btrfs" check --readonly --mode=lowmem "$img"
	t dump-tree "$side" "$n" "$b/btrfs" inspect-internal dump-tree "$img"
	rm -rf "$W/restore"; mkdir "$W/restore"
	if t restore "$side" "$n" "$b/btrfs" restore -x -S "$img" "$W/restore" && [ -z "${LIST:-}" ]; then
		local want got
		want=$(find "$W/src" | wc -l); got=$(find "$W/restore" | wc -l)
		[ "$want" = "$got" ] || note restore-count "$n" "$side" "MISMATCH: restored $got paths, source has $want"
		case $test in files|flat|compress)
			want=$(treehash "$W/src"); got=$(treehash "$W/restore")
			if [ "$want" = "$got" ]; then note restore-content "$n" "$side" "file contents sha256 $got, same as source"
			else note restore-content "$n" "$side" "MISMATCH: file contents sha256 $got, source $want"; fi ;;
		esac
	fi
	rm -rf "$W/restore"
	mount -o loop,ro "$img" "$W/mnt"
	t du "$side" "$n" "$b/btrfs" filesystem du -s "$W/mnt"
	if [ -n "${LIST:-}" ]; then
		T_OUT=$W/list t subvol-list "$side" "$n" "$b/btrfs" subvolume list "$W/mnt"
		[ -s "$W/list" ] && note subvol-list-lines "$n" "$side" "$(wc -l < "$W/list") lines"
	fi
	umount "$W/mnt"
}

# mkfs --rootdir with extra mkfs args, then the read-only commands
rootdir_test() {
	local n=$1; shift
	for side in "${sides[@]}"; do
		local img=$W/img-$side
		newimg "$img"
		if ! t mkfs "$side" "$n" "${bin[$side]}/mkfs.btrfs" -f "$@" --rootdir "$W/src" "$img"; then
			rm -f "$img"
			[ "$side" = "$first" ] && return
			img=$W/img-$first
			note mkfs "$n" "$side" "read-only steps below use the $first image"
		fi
		image_steps "$n" "$side" "$img"
		[ "$side" = "$first" ] || rm -f "$W/img-$side"
	done
	rm -f "$W/img-$first"
}

gen() { rm -rf "$W/src"; python3 "$here/btrfs-gen.py" "$1" "$2" "$W/src"; }

# empty filesystem mounted rw on $W/mnt, made by the first side
mount_empty() {
	newimg "$W/img"
	"${bin[$first]}/mkfs.btrfs" -f "$@" "$W/img" > /dev/null
	mount -o loop "$W/img" "$W/mnt"
}

kernel_listing() {
	local n=$1 extra=$2
	for side in "${sides[@]}"; do
		local b=${bin[$side]}
		T_OUT=$W/list t subvol-list "$side" "$n" "$b/btrfs" subvolume list "$W/mnt"
		note subvol-list-lines "$n" "$side" "$(wc -l < "$W/list") lines"
		t subvol-list-o "$side" "$n" "$b/btrfs" subvolume list -o "$W/mnt"
		t subvol-list-s "$side" "$n" "$b/btrfs" subvolume list -s "$W/mnt"
		t subvol-show "$side" "$n" "$b/btrfs" subvolume show "$extra"
		t fi-du "$side" "$n" "$b/btrfs" filesystem du -s "$W/mnt"
	done
}

# check --skip-qgroup-accounting of $W/img; older btrfs (Ubuntu 24.04's 6.6.3) only prints the usage
check_skip_qgroup() {
	local side=$1 n=$2 b=${bin[$1]}
	if "$b/btrfs" check --help 2>&1 | grep -q -e --skip-qgroup-accounting; then
		t check-skip-qgroup "$side" "$n" "$b/btrfs" check --readonly --skip-qgroup-accounting "$W/img"
	else
		note check-skip-qgroup "$n" "$side" "this btrfs has no --skip-qgroup-accounting"
	fi
}

offline_checks() {
	local n=$1
	for side in "${sides[@]}"; do
		t check "$side" "$n" "${bin[$side]}/btrfs" check --readonly "$W/img"
		t check-lowmem "$side" "$n" "${bin[$side]}/btrfs" check --readonly --mode=lowmem "$W/img"
	done
}

for n in $sizes; do
	case $test in
	files|flat|hardlinks|manylinks|deep|xattrs)
		gen "$test" "$n"; rootdir_test "$n" ;;
	compress)
		gen data "$n"; rootdir_test "$n" --compress zstd:15 ;;
	spreadlinks)
		# made by the kernel, so the file gets an older inode number than the
		# directories (backup trees hard linking into new directories)
		mount_empty
		python3 "$here/btrfs-gen.py" spreadlinks "$n" "$W/mnt"
		umount "$W/mnt"; offline_checks "$n" ;;
	inode-flags-dirs)
		# every 1000-file directory gets its own --inode-flags option
		gen files "$n"
		args=(); for ((i = 0; i * 1000 < n; i++)); do args+=(--inode-flags "nodatacow:$(printf 'd%05d' $i)"); done
		note inode-flags "$n" all "${#args[@]} options / 2"
		rootdir_test "$n" "${args[@]}" ;;
	inode-flags-files)
		# every 10th file gets its own --inode-flags option
		gen files "$n"
		args=(); for ((i = 0; i < n; i += 10)); do args+=(--inode-flags "nodatasum:$(printf 'd%05d/f%07d' $((i / 1000)) $i)"); done
		note inode-flags "$n" all "${#args[@]} options / 2"
		rootdir_test "$n" "${args[@]}" ;;
	subvols-mkfs)
		# mkfs --subvol for each of n directories, then list them
		gen subvols "$n"
		args=(); for ((i = 0; i < n; i++)); do args+=(--subvol "$(printf 's/%06d' $i)"); done
		LIST=1 rootdir_test "$n" "${args[@]}" ;;
	subvols)
		mount_empty
		t create-kernel "$first" "$n" python3 "$here/btrfs-subvols.py" create "$W/mnt" "$n"
		kernel_listing "$n" "$W/mnt/v$(printf '%06d' $((n - 1)))"
		umount "$W/mnt"; offline_checks "$n" ;;
	snapshots)
		mount_empty
		"${bin[$first]}/btrfs" -q subvolume create "$W/mnt/src"
		python3 "$here/btrfs-gen.py" files 100 "$W/mnt/src"
		mkdir "$W/mnt/snaps"
		t snapshot-kernel "$first" "$n" python3 "$here/btrfs-subvols.py" snapmany "$W/mnt/src" "$W/mnt/snaps" "$n"
		kernel_listing "$n" "$W/mnt/src"
		umount "$W/mnt"; offline_checks "$n" ;;
	qgroups)
		mount_empty
		"${bin[$first]}/btrfs" quota enable "$W/mnt"
		t create-kernel "$first" "$n" python3 "$here/btrfs-subvols.py" create "$W/mnt" "$n"
		"${bin[$first]}/btrfs" quota rescan -w "$W/mnt" > /dev/null
		# one level of parents: 1/k holds every 100th subvolume
		parents=$((n / 100))
		for ((k = 0; k < parents; k++)); do "${bin[$first]}/btrfs" qgroup create "1/$k" "$W/mnt"; done
		"${bin[$first]}/btrfs" subvolume list "$W/mnt" | awk '{print $2}' > "$W/ids"
		t qgroup-assign-all "$first" "$n" sh -c "i=0; while read id; do '${bin[$first]}/btrfs' qgroup assign --no-rescan 0/\$id 1/\$((i % $parents)) '$W/mnt'; i=\$((i+1)); done < '$W/ids'"
		for side in "${sides[@]}"; do
			b=${bin[$side]}
			T_OUT=$W/list t qgroup-show "$side" "$n" "$b/btrfs" qgroup show "$W/mnt"
			note qgroup-show-lines "$n" "$side" "$(wc -l < "$W/list") lines"
			t qgroup-show-pcre "$side" "$n" "$b/btrfs" qgroup show -pcre "$W/mnt"
			t qgroup-show-sort "$side" "$n" "$b/btrfs" qgroup show --sort=-excl,qgroupid "$W/mnt"
			t qgroup-show-json "$side" "$n" "$b/btrfs" --format json qgroup show "$W/mnt"
		done
		if [ ${#sides[@]} -gt 1 ]; then
			same qgroup-show-same "$n" qgroup show "$W/mnt"
			same qgroup-show-pcre-same "$n" qgroup show -pcre "$W/mnt"
			same qgroup-show-sort-same "$n" qgroup show --sort=-excl,qgroupid "$W/mnt"
			same qgroup-show-json-same "$n" --format json qgroup show -pcre "$W/mnt"
		fi
		umount "$W/mnt"; offline_checks "$n" ;;
	send-multi)
		# one "btrfs send -c" of n read-only snapshots, then receive the stream
		mount_empty
		"${bin[$first]}/btrfs" -q subvolume create "$W/mnt/src"
		python3 "$here/btrfs-gen.py" files 100 "$W/mnt/src"
		mkdir "$W/mnt/snaps"
		t snapshot-kernel "$first" "$n" python3 "$here/btrfs-subvols.py" snapchain "$W/mnt/src" "$W/mnt/snaps" "$n"
		snaps=(); for ((i = 1; i < n; i++)); do snaps+=("$W/mnt/snaps/$(printf 'snap%06d' $i)"); done
		for side in "${sides[@]}"; do
			b=${bin[$side]}
			"$b/btrfs" -q send -f "$W/stream0" "$W/mnt/snaps/snap000000"
			t send-c "$side" "$n" "$b/btrfs" -q send -c "$W/mnt/snaps/snap000000" -f "$W/stream" "${snaps[@]}"
			note stream "$n" "$side" "$(stat -c %s "$W/stream") bytes, sha256 $(sha256sum < "$W/stream" | cut -c1-16)"
			newimg "$W/dimg"; "${bin[$first]}/mkfs.btrfs" -f "$W/dimg" > /dev/null
			mount -o loop "$W/dimg" "$W/dst"
			"$b/btrfs" -q receive -f "$W/stream0" "$W/dst"
			t receive "$side" "$n" "$b/btrfs" -q receive -f "$W/stream" "$W/dst"
			note received "$n" "$side" "$("$b/btrfs" subvolume list "$W/dst" | wc -l) subvolumes"
			umount "$W/dst"; rm -f "$W/dimg" "$W/stream" "$W/stream0"
		done
		# the same snapshots sent one by one with -p, for comparison
		for side in "${sides[@]}"; do
			b=${bin[$side]}
			t send-p-loop "$side" "$n" sh -c "'$b/btrfs' -q send -f '$W/stream' '${snaps[0]}' && for i in \$(seq 1 $((n - 1))); do '$b/btrfs' -q send -p '$W/mnt/snaps/snap'\$(printf %06d \$((i - 1))) -f /dev/stdout '$W/mnt/snaps/snap'\$(printf %06d \$i) >> '$W/stream' || exit 1; done"
			rm -f "$W/stream"
		done
		umount "$W/mnt"; offline_checks "$n" ;;
	reflink)
		# one 4 KiB data extent cloned to n offsets of the same file (n + 1 references)
		mount_empty
		t reflink-kernel "$first" "$n" python3 "$here/btrfs-subvols.py" reflink "$W/mnt/f" "$n"
		sync; umount "$W/mnt"; offline_checks "$n" ;;
	send-files)
		# full send of one snapshot with n files, then receive it
		mount_empty
		"${bin[$first]}/btrfs" -q subvolume create "$W/mnt/src"
		python3 "$here/btrfs-gen.py" files "$n" "$W/mnt/src"
		"${bin[$first]}/btrfs" -q subvolume snapshot -r "$W/mnt/src" "$W/mnt/snap"
		for side in "${sides[@]}"; do
			b=${bin[$side]}
			t send "$side" "$n" "$b/btrfs" -q send -f "$W/stream" "$W/mnt/snap"
			newimg "$W/dimg"; "${bin[$first]}/mkfs.btrfs" -f "$W/dimg" > /dev/null
			mount -o loop "$W/dimg" "$W/dst"
			t receive "$side" "$n" "$b/btrfs" -q receive -f "$W/stream" "$W/dst"
			umount "$W/dst"; rm -f "$W/dimg" "$W/stream"
		done
		umount "$W/mnt"; offline_checks "$n" ;;
	convert|convert-4k)
		if [ $test = convert ]; then gen files "$n"; else gen 4k "$n"; fi
		rm -f "$W/ext4.img"; truncate -s 8G "$W/ext4.img"
		mkfs.ext4 -q -F -d "$W/src" "$W/ext4.img"
		for side in "${sides[@]}"; do
			cp --sparse=always "$W/ext4.img" "$W/img"
			t convert "$side" "$n" "${bin[$side]}/btrfs-convert" "$W/img"
			t check "$side" "$n" "${bin[$side]}/btrfs" check --readonly "$W/img"
			rm -f "$W/img"
		done
		rm -f "$W/ext4.img" ;;
	qgroup-check|snap-flat)
		# n snapshots of one subvolume, added between sizes; qgroup-check: quota on and
		# ${QFILES:-100000} files of 4 KiB; snap-flat: no quota, ${QFILES:-100000} small files in one directory
		if [ -z "${made:-}" ]; then
			mount_empty
			if [ $test = qgroup-check ]; then
				"${bin[$first]}/btrfs" quota enable "$W/mnt"
				"${bin[$first]}/btrfs" -q subvolume create "$W/mnt/src"
				python3 "$here/btrfs-gen.py" 4k "${QFILES:-100000}" "$W/mnt/src"
			else
				"${bin[$first]}/btrfs" -q subvolume create "$W/mnt/src"
				python3 "$here/btrfs-gen.py" flat "${QFILES:-100000}" "$W/mnt/src"
			fi
			mkdir "$W/mnt/snaps"; made=0
		else
			mount -o loop "$W/img" "$W/mnt"
		fi
		python3 "$here/btrfs-subvols.py" snapmany "$W/mnt/src" "$W/mnt/snaps" "$n" "$made"; made=$n
		[ $test = qgroup-check ] && "${bin[$first]}/btrfs" quota rescan -w "$W/mnt" > /dev/null
		umount "$W/mnt"
		for side in "${sides[@]}"; do
			b=${bin[$side]}
			t check "$side" "$n" "$b/btrfs" check --readonly "$W/img"
			[ $test = qgroup-check ] && check_skip_qgroup "$side" "$n"
		done ;;
	qgroup-verify)
		# n read-only snapshots of src (${QFILES:-100000} files of 4 KiB), added between sizes,
		# in 1/0 and 1/1 by parity, both in 2/0; after each round of snapshots src is changed
		# (files overwritten, deleted, added), a writable snapshot of the newest one changed too
		# and some src files cloned into refl, so shared tree blocks are COWed (full backrefs)
		# and data extents are shared across subvolumes. Every side prints check --qgroup-report;
		# the qgroup numbers must be the same on every side.
		if [ -z "${made:-}" ]; then
			mount_empty
			"${bin[$first]}/btrfs" quota enable "$W/mnt"
			"${bin[$first]}/btrfs" -q subvolume create "$W/mnt/src"
			"${bin[$first]}/btrfs" -q subvolume create "$W/mnt/refl"
			python3 "$here/btrfs-gen.py" 4k "${QFILES:-100000}" "$W/mnt/src"
			mkdir "$W/mnt/snaps" "$W/mnt/rw"
			for g in 1/0 1/1 2/0; do "${bin[$first]}/btrfs" qgroup create "$g" "$W/mnt"; done
			for g in 1/0 1/1; do "${bin[$first]}/btrfs" qgroup assign --no-rescan "$g" 2/0 "$W/mnt"; done
			"${bin[$first]}/btrfs" qgroup assign --no-rescan "0/$("${bin[$first]}/btrfs" inspect-internal rootid "$W/mnt/src")" 1/0 "$W/mnt"
			"${bin[$first]}/btrfs" qgroup assign --no-rescan "0/$("${bin[$first]}/btrfs" inspect-internal rootid "$W/mnt/refl")" 1/1 "$W/mnt"
			made=0; round=0; rws=0
		else
			mount -o loop "$W/img" "$W/mnt"
		fi
		python3 "$here/btrfs-subvols.py" snapmany "$W/mnt/src" "$W/mnt/snaps" "$n" "$made"
		"${bin[$first]}/btrfs" subvolume list "$W/mnt" |
			awk -v made="$made" '$NF ~ /^snaps\/snap/ && substr($NF, 11) + 0 >= made { print $2, substr($NF, 11) % 2 }' |
			while read -r id g; do "${bin[$first]}/btrfs" qgroup assign --no-rescan "0/$id" "1/$g" "$W/mnt"; done 2>&1 |
			grep -v 'rescan needed' >&2
		made=$n
		python3 "$here/btrfs-subvols.py" churn "$W/mnt/src" "$round" 50 70 300 "$W/mnt/refl/c$round" 50
		if [ "$n" -gt 0 ]; then
			rw=$W/mnt/rw/r$(printf '%04d' $round)
			"${bin[$first]}/btrfs" -q subvolume snapshot "$W/mnt/snaps/snap$(printf '%06d' $((n - 1)))" "$rw"
			"${bin[$first]}/btrfs" qgroup assign --no-rescan "0/$("${bin[$first]}/btrfs" inspect-internal rootid "$rw")" 2/0 "$W/mnt" 2>&1 |
				grep -v 'rescan needed' >&2
			python3 "$here/btrfs-subvols.py" churn "$rw" $((round + 100)) 500 700 30
			rws=$((rws + 1))
		fi
		round=$((round + 1))
		"${bin[$first]}/btrfs" quota rescan -w "$W/mnt" > /dev/null
		sync; umount "$W/mnt"
		"${bin[$first]}/btrfs" inspect-internal dump-tree -t extent "$W/img" > "$W/tree"
		note layout "$n" all "$(grep -c 'shared block backref' "$W/tree") shared block refs, $(grep -c 'shared data backref' "$W/tree") shared data refs, $(grep -c 'FULL_BACKREF' "$W/tree") FULL_BACKREF tree blocks"
		rm -f "$W/tree"
		for side in "${sides[@]}"; do
			b=${bin[$side]}
			t check "$side" "$n" "$b/btrfs" check --readonly "$W/img"
			check_skip_qgroup "$side" "$n"
			rm -f "$W/qreport-$side"
			# exit 1 with a full report: some qgroups differ from the numbers on disk
			T_OUT=$W/qreport-$side t qgroup-report "$side" "$n" "$b/btrfs" check --readonly --qgroup-report "$W/img"
			rc=$?
			touch "$W/qreport-$side"
			cp "$W/qreport-$side" "$LOGDIR/$test-report-$side-$n.txt"
			# the numbers only, without the header lines that name the image path and the UUID
			grep -E '^(Counts for qgroup id|our:|disk:|diff:)' "$W/qreport-$side" | tr -s '\t' ' ' > "$W/qnums-$side"
			q=$(grep -c '^Counts for qgroup id' "$W/qnums-$side")
			l=$(wc -l < "$W/qnums-$side")
			# skipped or killed: no report, or one cut short
			case $rc in 0|1) ;; *) q=0 ;; esac
			if [ "$q" = 0 ]; then
				note qgroup-report-same "$n" "$side" "NO REPORT (exit $rc)"
				[ "$side" = "$first" ] && rm -f "$W/qnums-$first"
				continue
			fi
			note qgroup-report-diff "$n" "$side" "$(grep -c 'are different' "$W/qnums-$side") of $q qgroups are different (ours vs disk)$(grep -m1 -i rescan "$W/qreport-$side" | sed 's/^/; /')"
			if [ "$side" = "$first" ]; then
				note qgroup-report-same "$n" "$side" "$q qgroups ($((n + rws + 6)) expected), $l lines (reference)"
			elif [ ! -e "$W/qnums-$first" ]; then
				note qgroup-report-same "$n" "$side" "$q qgroups, $l lines; nothing to compare with, no report from $first"
			elif cmp -s "$W/qnums-$first" "$W/qnums-$side"; then
				note qgroup-report-same "$n" "$side" "$q qgroups, $l lines identical to $first"
			else
				note qgroup-report-same "$n" "$side" "MISMATCH with $first ($q qgroups, $l lines): $(diff -U0 "$W/qnums-$first" "$W/qnums-$side" | sed -n '3,5p' | tr '\n|' ' /' | cut -c1-200)"
			fi
		done
		for side in "${sides[@]}"; do rm -f "$W/qreport-$side" "$W/qnums-$side"; done ;;
	restore-frag)
		# one preallocated extent, 4 KiB written every 8 KiB: n file extent items into the same disk extent
		mount_empty
		python3 -c "
import os, sys
fd = os.open(sys.argv[1], os.O_WRONLY | os.O_CREAT, 0o644)
os.posix_fallocate(fd, 0, int(sys.argv[2]) * 8192)
for i in range(int(sys.argv[2])):
    os.pwrite(fd, b'y%07d' % i * 512, i * 8192)
os.close(fd)" "$W/mnt/big" "$n"
		sync; want=$(sha256sum < "$W/mnt/big" | cut -d' ' -f1)
		umount "$W/mnt"
		restore_file_steps "$n" big "$want" ;;
	restore-overwrite)
		# n * 8 KiB written at once, then 4 KiB overwritten every 8 KiB (databases, VM images):
		# the old extents (up to 128 MiB each) stay referenced by n file extent items
		mount_empty
		python3 -c "
import os, sys
n = int(sys.argv[2])
fd = os.open(sys.argv[1], os.O_WRONLY | os.O_CREAT, 0o644)
os.write(fd, b''.join(b'a%07d' % i * 512 for i in range(2 * n)))
os.fsync(fd)
for i in range(n):
    os.pwrite(fd, b'b%07d' % i * 512, i * 8192)
os.fsync(fd)
os.close(fd)" "$W/mnt/big" "$n"
		sync; want=$(sha256sum < "$W/mnt/big" | cut -d' ' -f1)
		umount "$W/mnt"
		restore_file_steps "$n" big "$want" ;;
	qgroup-children)
		# n subvolume qgroups, all members of 1/0
		mount_empty
		"${bin[$first]}/btrfs" quota enable "$W/mnt"
		python3 "$here/btrfs-subvols.py" create "$W/mnt" "$n"
		"${bin[$first]}/btrfs" quota rescan -w "$W/mnt" > /dev/null
		"${bin[$first]}/btrfs" qgroup create 1/0 "$W/mnt"
		for id in $("${bin[$first]}/btrfs" subvolume list "$W/mnt" | awk '{print $2}'); do
			"${bin[$first]}/btrfs" qgroup assign --no-rescan "0/$id" 1/0 "$W/mnt"
		done
		for side in "${sides[@]}"; do
			b=${bin[$side]}
			T_OUT=$W/list t qgroup-show-c "$side" "$n" "$b/btrfs" qgroup show -c "$W/mnt"
			note qgroup-show-c-output "$n" "$side" "$(wc -c < "$W/list") bytes, $(wc -l < "$W/list") lines"
			T_OUT=$W/list t qgroup-show-p "$side" "$n" "$b/btrfs" qgroup show -p "$W/mnt"
			note qgroup-show-p-output "$n" "$side" "$(wc -c < "$W/list") bytes"
			t qgroup-show-c-json "$side" "$n" "$b/btrfs" --format json qgroup show -c "$W/mnt"
		done
		if [ ${#sides[@]} -gt 1 ]; then
			same qgroup-show-same "$n" qgroup show "$W/mnt"
			same qgroup-show-p-same "$n" qgroup show -p "$W/mnt"
			same qgroup-show-pcre-same "$n" qgroup show -pcre "$W/mnt"
			same qgroup-show-json-same "$n" --format json qgroup show -pcre "$W/mnt"
		fi
		umount "$W/mnt" ;;
	qgroup-layout)
		# n subvolumes in small groups, all lists of parents and children short:
		# 1/k holds 3 subvolumes, every 10th subvolume is also in the next 1/k, 2/m holds 4 of 1/k
		mount_empty
		"${bin[$first]}/btrfs" quota enable "$W/mnt"
		python3 "$here/btrfs-subvols.py" create "$W/mnt" "$n"
		"${bin[$first]}/btrfs" subvolume list "$W/mnt" | awk '{print $2}' > "$W/ids"
		groups=$(( (n + 2) / 3 + 1 ))
		for ((k = 0; k < groups; k++)); do
			"${bin[$first]}/btrfs" qgroup create "1/$k" "$W/mnt"
			[ $((k % 4)) = 0 ] && "${bin[$first]}/btrfs" qgroup create "2/$((k / 4))" "$W/mnt"
			"${bin[$first]}/btrfs" qgroup assign --no-rescan "1/$k" "2/$((k / 4))" "$W/mnt"
		done
		i=0
		while read -r id; do
			"${bin[$first]}/btrfs" qgroup assign --no-rescan "0/$id" "1/$((i / 3))" "$W/mnt"
			[ $((i % 10)) = 0 ] && "${bin[$first]}/btrfs" qgroup assign --no-rescan "0/$id" "1/$((i / 3 + 1))" "$W/mnt"
			i=$((i + 1))
		done < "$W/ids"
		"${bin[$first]}/btrfs" quota rescan -w "$W/mnt" > /dev/null
		for side in "${sides[@]}"; do
			t qgroup-show-pcre "$side" "$n" "${bin[$side]}/btrfs" qgroup show -pcre "$W/mnt"
		done
		if [ ${#sides[@]} -gt 1 ]; then
			same qgroup-show-same "$n" qgroup show "$W/mnt"
			same qgroup-show-p-same "$n" qgroup show -p "$W/mnt"
			same qgroup-show-c-same "$n" qgroup show -c "$W/mnt"
			same qgroup-show-pcre-same "$n" qgroup show -pcre "$W/mnt"
			same qgroup-show-pc-path-same "$n" qgroup show -pc --sort=path "$W/mnt"
			same qgroup-show-json-same "$n" --format json qgroup show -pcre "$W/mnt"
		fi
		umount "$W/mnt" ;;
	nested)
		# a chain of n subvolumes, each created inside the previous one
		mount_empty
		"${bin[$first]}/btrfs" quota enable "$W/mnt"
		t create-kernel "$first" "$n" python3 "$here/btrfs-subvols.py" nested "$W/mnt" "$n"
		"${bin[$first]}/btrfs" quota rescan -w "$W/mnt" > /dev/null
		for side in "${sides[@]}"; do
			b=${bin[$side]}
			T_OUT=$W/list t subvol-list "$side" "$n" "$b/btrfs" subvolume list "$W/mnt"
			note subvol-list-output "$n" "$side" "$(wc -l < "$W/list") lines, longest $(awk '{ if (length > m) m = length } END { print m + 0 }' "$W/list") chars"
			t subvol-list-a "$side" "$n" "$b/btrfs" subvolume list -a "$W/mnt"
			t qgroup-show "$side" "$n" "$b/btrfs" qgroup show "$W/mnt"
		done
		umount "$W/mnt"; offline_checks "$n" ;;
	*)
		echo "unknown test $test" >&2; exit 2 ;;
	esac
done
rm -rf "$W/src"
