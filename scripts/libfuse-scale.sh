#!/bin/bash
# One scenario of libfuse example filesystems at scale; prints markdown rows.
#
#   libfuse-scale.sh <scenario> <fs> <sizes...>
#
# scenario  bigdir    sizes = files in one directory: ls -f, ls -l, find, rm -rf
#           deep      sizes = depth of a directory chain: find, walk to the bottom, rm -rf
#           rename    sizes = procs:ops of the rename/unlink storm, plus the corner cases once
#           fsstress  sizes = procs:ops of xfstests fsstress, for every seed
#           fio       sizes = fio numjobs: random read/write for FIO_SECS, then a verify pass
# fs        passthrough passthrough_fh passthrough_ll passthrough_hp memfs_ll
#           null (fio only); memfs_ll keeps everything in memory, so its trees are
#           made through the mount and all commands run on one mount
#
# Environment:
#   BUILDS    "name=<meson build dir> ..."; a name containing "asan" runs with
#             sanitizer logs, the name "distro" loads the system libfuse3 (LIBDIR)
#   WORK      scratch directory, a tmpfs is mounted on WORK/backing
#   TIMEOUT   seconds per timed command (default 900)
#   MODES     daemon thread modes for rename/fsstress/fio:
#             default clone_fd max_threads=<n> single
#   SEEDS     fsstress / storm seeds (default "1 2")
#   FSSTRESS  path of the fsstress binary
#   FIO_SECS  seconds of the timed fio run (default 30)
#   SCRIPTS   directory of the helper scripts
#   LSAN_SUPP LeakSanitizer suppressions
#
# Must run as root: mounts without fusermount, drops caches, aborts hung
# connections.

set -u

SCEN=$1 FS=$2
shift 2
SIZES=("$@")
TIMEOUT=${TIMEOUT:-900}
MODES=${MODES:-default}
SEEDS=${SEEDS:-1 2}
FIO_SECS=${FIO_SECS:-30}
LIBDIR=${LIBDIR:-/usr/lib/x86_64-linux-gnu}
BACK=$WORK/backing
MNT=$WORK/mnt
LOG=$WORK/log
SAN=$WORK/sanitizer
mkdir -p "$BACK" "$LOG" "$SAN"
export LC_ALL=C

mountpoint -q "$BACK" || mount -t tmpfs -o size=6g,nr_inodes=4m tmpfs "$BACK"
mountpoint -q /sys/fs/fuse/connections || mount -t fusectl none /sys/fs/fuse/connections
ulimit -n 1048576 2>/dev/null || ulimit -n 65536

declare -A BDIR
BNAMES=()
for b in $BUILDS; do
	BDIR[${b%%=*}]=${b#*=}
	BNAMES+=("${b%%=*}")
done

note() { echo "$*" >&2; }

secs_since() { awk -v s="$1" -v e="$(date +%s.%N)" 'BEGIN { printf "%.2f", e - s }'; }

mb() { awk '/^'"$2"':/ { printf "%.0f", $2 / 1024 }' "/proc/$1/status" 2>/dev/null; }

# start_fs <build> <mode> <tag>: mounts $FS of <build> on $MNT, sets PID and ROOT
start_fs()
{
	local b=$1 mode=$2 tag=$3 bin=${BDIR[$1]}/example/$FS
	local -a opts=() cmd=() env=()
	case $mode in
	default) ;;
	clone_fd) [ "$FS" = passthrough_hp ] && opts=(--clone-fd) || opts=(-o clone_fd) ;;
	max_threads=*) [ "$FS" = passthrough_hp ] && opts=(--num-threads "${mode#*=}") ||
				opts=(-o "$mode") ;;
	single) [ "$FS" = passthrough_hp ] && opts=(--single) || opts=(-s) ;;
	*) note "unknown mode $mode"; return 1 ;;
	esac
	case $FS in
	passthrough|passthrough_fh)
		cmd=("$bin" -f "${opts[@]}" "$MNT"); ROOT=$MNT$BACK ;;
	passthrough_ll)
		cmd=("$bin" -f -o "source=$BACK" "${opts[@]}" "$MNT"); ROOT=$MNT ;;
	passthrough_hp)
		cmd=("$bin" --foreground "${opts[@]}" "$BACK" "$MNT"); ROOT=$MNT ;;
	null|memfs_ll)
		cmd=("$bin" -f "${opts[@]}" "$MNT"); ROOT=$MNT ;;
	esac
	PID=
	if [ ! -x "$bin" ]; then
		note "$tag: $bin not built"
		return 2
	fi
	if [ "$FS" = null ]; then
		rm -rf "$MNT"; : > "$MNT"
	else
		rm -f "$MNT" 2>/dev/null; mkdir -p "$MNT"
	fi
	case $b in
	*asan*)
		env=(ASAN_OPTIONS="log_path=$SAN/$tag,detect_leaks=1,handle_abort=1"
		     UBSAN_OPTIONS="print_stacktrace=1,log_path=$SAN/$tag"
		     LSAN_OPTIONS="suppressions=${LSAN_SUPP:-/dev/null}") ;;
	distro)
		env=(LD_LIBRARY_PATH="$LIBDIR") ;;
	esac
	env "${env[@]}" "${cmd[@]}" > "$LOG/$tag.daemon" 2>&1 &
	PID=$!
	local i
	for i in $(seq 1 200); do
		if awk -v m="$MNT" '$2 == m && $3 ~ /^fuse/ { f = 1 } END { exit !f }' /proc/mounts; then
			grep -m1 -o '/[^ ]*libfuse3[^ ]*' "/proc/$PID/maps" > "$LOG/$tag.lib" 2>/dev/null
			return 0
		fi
		kill -0 $PID 2>/dev/null || break
		sleep 0.1
	done
	note "$tag: mount failed"; tail -5 "$LOG/$tag.daemon" >&2
	stop_fs
	return 1
}

# stop_fs: unmounts, sets HWM (peak MB) and EXIT; aborts the connection when
# umount hangs. Not in $(...): the daemon is a child of this shell only.
stop_fs()
{
	local dev i
	[ -n "$PID" ] || { HWM=-; EXIT=-; return; }
	HWM=$(mb $PID VmHWM)
	if awk -v m="$MNT" '$2 == m { f = 1 } END { exit !f }' /proc/mounts; then
		if ! timeout 60 umount "$MNT" 2>> "$LOG/umount.err"; then
			dev=$(awk -v m="$MNT" '$5 == m { print $3 }' /proc/self/mountinfo | tail -1)
			echo 1 > "/sys/fs/fuse/connections/${dev#*:}/abort" 2>/dev/null
			umount -l "$MNT" 2>> "$LOG/umount.err"
			note "umount of $MNT hung, connection aborted"
		fi
	fi
	for i in $(seq 1 600); do
		kill -0 $PID 2>/dev/null || break
		sleep 0.1
	done
	if kill -0 $PID 2>/dev/null; then
		kill -9 $PID
		wait $PID 2>/dev/null
		EXIT=killed
	else
		wait $PID; EXIT=$?
	fi
	HWM=${HWM:-?}
}

# mount_failed <rc of start_fs>
mount_failed() { [ "$1" = 2 ] && echo "not in this build" || echo "mount failed"; }

# sanitizer <tag>: "-" or "<n> reports: <first summary>"
sanitizer()
{
	local f n=0 first=
	for f in "$SAN/$1".*; do
		[ -e "$f" ] || continue
		n=$((n + 1))
		[ -n "$first" ] || first=$(grep -m1 '^SUMMARY:' "$f" || head -1 "$f")
	done
	[ $n = 0 ] && echo - || echo "$n: ${first//|//}"
}

# timed <tag> <command string>: runs it under bash with $TIMEOUT, sets T RC OUT
timed()
{
	local s
	s=$(date +%s.%N)
	timeout -k 10 "$TIMEOUT" bash -c "$2" > "$LOG/$1.out" 2> "$LOG/$1.err"
	RC=$?
	T=$(secs_since "$s")
	[ $RC = 124 ] || [ $RC = 137 ] && T="timeout >$TIMEOUT"
	OUT=$(head -c 200 "$LOG/$1.out" | tr '\n' ' ')
}

fresh_backing() { find "$BACK" -mindepth 1 -delete 2>/dev/null || rm -rf "${BACK:?}"/*; }

check() { [ "$1" = "$2" ] && echo "ok $1" || echo "BAD $1 (want $2)"; }

# one mount: cold run, warm run, RSS, drop caches, RSS again
cold_warm()
{
	local b=$1 n=$2 op=$3 cmd=$4 want=$5 tag=$SCEN-$FS-$1-$2-${3// /_}
	local cold warm chk rss rss2
	if [ -n "${SKIP[$b-$op]:-}" ]; then
		echo "| $SCEN | $n | $FS | $b | $op | skipped, ${SKIP[$b-$op]} | | | | | | | |"
		return
	fi
	start_fs "$b" default "$tag"; sr=$?
	if [ $sr != 0 ]; then
		echo "| $SCEN | $n | $FS | $b | $op | $(mount_failed $sr) | | | | | | | $(sanitizer "$tag") |"
		return
	fi
	timed "$tag-cold" "${cmd//@/$ROOT}"
	cold=$T; chk=$(check "$OUT" "$want")
	[ $RC = 0 ] || chk="rc $RC: $chk $(head -c 120 "$LOG/$tag-cold.err" | tr '\n|' '  ')"
	case $cold in
	timeout*)
		SKIP[$b-$op]="timed out at $n"
		warm=- ;;
	*)
		timed "$tag-warm" "${cmd//@/$ROOT}"
		warm=$T
		[ "$(check "$OUT" "$want")" = "ok $want" ] || chk="$chk; warm: $(check "$OUT" "$want")" ;;
	esac
	rss=$(mb $PID VmRSS)
	sync; echo 2 > /proc/sys/vm/drop_caches; sleep 3
	rss2=$(mb $PID VmRSS)
	stop_fs
	echo "| $SCEN | $n | $FS | $b | $op | $cold | $warm | $chk | $rss | $rss2 | $HWM | $EXIT | $(sanitizer "$tag") |"
}

one_shot()
{
	local b=$1 n=$2 op=$3 cmd=$4 post=$5 tag=$SCEN-$FS-$1-$2-${3// /_}
	local chk
	if [ -n "${SKIP[$b-$op]:-}" ]; then
		echo "| $SCEN | $n | $FS | $b | $op | skipped, ${SKIP[$b-$op]} | | | | | | | |"
		return
	fi
	start_fs "$b" default "$tag"; sr=$?
	if [ $sr != 0 ]; then
		echo "| $SCEN | $n | $FS | $b | $op | $(mount_failed $sr) | | | | | | | $(sanitizer "$tag") |"
		return
	fi
	timed "$tag" "${cmd//@/$ROOT}"
	case $T in timeout*) SKIP[$b-$op]="timed out at $n" ;; esac
	chk="rc $RC, $(bash -c "$post" 2>&1 | tr '\n|' '  ')"
	stop_fs
	echo "| $SCEN | $n | $FS | $b | $op | $T | - | $chk | - | - | $HWM | $EXIT | $(sanitizer "$tag") |"
}

# same_mount <build> <n> {<label> <command> <want>}...: for a filesystem without
# a backing directory (memfs_ll), every command once, in order, on one mount;
# want "-" reports the exit code only
same_mount()
{
	local b=$1 n=$2 tag=$SCEN-$FS-$1-$2 sr chk label cmd want rss
	shift 2
	if [ -n "${SKIP[$b-create]:-}" ]; then
		echo "| $SCEN | $n | $FS | $b | all | skipped, create ${SKIP[$b-create]} | | | | | | | |"
		return
	fi
	start_fs "$b" default "$tag"; sr=$?
	if [ $sr != 0 ]; then
		echo "| $SCEN | $n | $FS | $b | all | $(mount_failed $sr) | | | | | | | $(sanitizer "$tag") |"
		return
	fi
	while [ $# -ge 3 ]; do
		label=$1 cmd=$2 want=$3
		shift 3
		timed "$tag-${label// /_}" "${cmd//@/$ROOT}"
		case $T in timeout*) SKIP[$b-$label]="timed out at $n" ;; esac
		if [ "$want" = - ]; then
			chk="rc $RC"
		else
			chk=$(check "$OUT" "$want")
			[ $RC = 0 ] || chk="rc $RC: $chk"
		fi
		[ $RC = 0 ] || chk="$chk $(head -c 120 "$LOG/$tag-${label// /_}.err" | tr '\n|' '  ')"
		echo "| $SCEN | $n | $FS | $b | $label | $T | - | $chk | $(mb $PID VmRSS) | | | | |"
	done
	sync; echo 2 > /proc/sys/vm/drop_caches; sleep 3
	rss=$(mb $PID VmRSS)
	stop_fs
	echo "| $SCEN | $n | $FS | $b | (end of mount) | | | | | $rss | $HWM | $EXIT | $(sanitizer "$tag") |"
}

declare -A SKIP
GEN="python3 $SCRIPTS/libfuse-gen.py"
REN="python3 $SCRIPTS/libfuse-renames.py"

case $SCEN in
bigdir)
	echo "| scenario | files | fs | build | command | cold (s) | warm (s) | result | RSS after warm (MB) | RSS after drop_caches (MB) | peak RSS (MB) | exit | sanitizer |"
	echo "|---|---|---|---|---|---|---|---|---|---|---|---|---|"
	for n in "${SIZES[@]}"; do
		for b in "${BNAMES[@]}"; do
			fresh_backing
			if [ "$FS" = memfs_ll ]; then
				same_mount "$b" "$n" \
					"create" "$GEN flat @/big $n" - \
					"ls -f" "ls -f @/big | wc -l" $((n + 2)) \
					"ls -l" "ls -l --color=never @/big | wc -l" $((n + 1)) \
					"find -type f" "find @/big -type f | wc -l" "$n" \
					"stat each" "cd @/big && find . -type f -printf '%s\n' | wc -l" "$n" \
					"rm -rf" "rm -rf @/big" -
				continue
			fi
			s=$(date +%s.%N); $GEN flat "$BACK/big" "$n"; note "created $n files in $(secs_since "$s") s"
			cold_warm "$b" "$n" "ls -f" "ls -f @/big | wc -l" $((n + 2))
			cold_warm "$b" "$n" "ls -l" "ls -l --color=never @/big | wc -l" $((n + 1))
			cold_warm "$b" "$n" "find -type f" "find @/big -type f | wc -l" "$n"
			cold_warm "$b" "$n" "stat each" "cd @/big && find . -type f -printf '%s\n' | wc -l" "$n"
			one_shot "$b" "$n" "rm -rf" "rm -rf @/big" \
				"[ -e '$BACK/big' ] && echo left: \$(ls -f '$BACK/big' | wc -l) || echo removed"
			one_shot "$b" "$n" "create" "$GEN flat @/big $n" \
				"echo \$((\$(ls -f '$BACK/big' | wc -l) - 2)) files in backing"
		done
	done
	;;
deep)
	echo "| scenario | depth | fs | build | command | cold (s) | warm (s) | result | RSS after warm (MB) | RSS after drop_caches (MB) | peak RSS (MB) | exit | sanitizer |"
	echo "|---|---|---|---|---|---|---|---|---|---|---|---|---|"
	for n in "${SIZES[@]}"; do
		for b in "${BNAMES[@]}"; do
			fresh_backing
			if [ "$FS" = memfs_ll ]; then
				same_mount "$b" "$n" \
					"create" "$GEN chain @/deep $n" - \
					"find" "find @/deep | wc -l" $((n + 2)) \
					"walk+stat bottom" "$GEN walk @/deep $n" "$n ok" \
					"rm -rf" "rm -rf @/deep" -
				continue
			fi
			$GEN chain "$BACK/deep" "$n"
			cold_warm "$b" "$n" "find" "find @/deep | wc -l" $((n + 2))
			cold_warm "$b" "$n" "walk+stat bottom" "$GEN walk @/deep $n" "$n ok"
			one_shot "$b" "$n" "rm -rf" "rm -rf @/deep" \
				"[ -e '$BACK/deep' ] && echo left: \$(find '$BACK/deep' | wc -l) || echo removed"
			one_shot "$b" "$n" "create" "$GEN chain @/deep $n" \
				"echo \$((\$(find '$BACK/deep' -type d | wc -l) - 1)) levels in backing"
		done
	done
	;;
rename)
	echo "| scenario | procs:ops | fs | build | mode | seed | seconds | counters | peak RSS (MB) | exit | .fuse_hidden left after umount | sanitizer |"
	echo "|---|---|---|---|---|---|---|---|---|---|---|---|"
	for po in "${SIZES[@]}"; do
		for b in "${BNAMES[@]}"; do
			for mode in $MODES; do
				for seed in $SEEDS; do
					tag=$SCEN-$FS-$b-${mode//=/}-$seed-${po//:/x}
					fresh_backing
					start_fs "$b" "$mode" "$tag"; sr=$?
					if [ $sr != 0 ]; then
						echo "| rename | $po | $FS | $b | $mode | $seed | $(mount_failed $sr) | | | | | $(sanitizer "$tag") |"
						continue
					fi
					mkdir -p "$LOG/$tag.tmp"
					bk=$BACK; [ "$FS" = memfs_ll ] && bk=-
					timed "$tag" "STORM_TMP=$LOG/$tag.tmp $REN storm $ROOT $bk ${po%:*} ${po#*:} $seed"
					res=$(grep -v '^#' "$LOG/$tag.out" | head -1)
					[ $RC = 0 ] || res="rc $RC: $res $(tail -c 200 "$LOG/$tag.err" | tr '\n|' '  ')"
					stop_fs
					hidden=$(find "$BACK" -name '.fuse_hidden*' | wc -l)
					echo "| rename | $po | $FS | $b | $mode | $seed | $T | $res | $HWM | $EXIT | $hidden | $(sanitizer "$tag") |"
				done
			done
		done
	done
	echo
	echo "Corner cases: results that differ from the same script on the backing tmpfs"
	echo
	echo "| fs | build | case | backing tmpfs | through FUSE |"
	echo "|---|---|---|---|---|"
	fresh_backing
	$REN edges "$BACK/ref" > "$LOG/edges-ref.out" 2>&1
	for b in "${BNAMES[@]}"; do
		tag=$SCEN-$FS-$b-edges
		fresh_backing
		start_fs "$b" default "$tag"; sr=$?
		[ $sr = 0 ] || { echo "| $FS | $b | $(mount_failed $sr) | | |"; continue; }
		timed "$tag" "$REN edges $ROOT/edges"
		stop_fs
		awk -v fs="$FS" -v b="$b" '
			{ k = $1; $1 = "" }
			NR == FNR { ref[k] = $0; next }
			$0 != ref[k] { gsub(/\|/, "/"); printf "| %s | %s | %s | %s | %s |\n", fs, b, k, ref[k], $0; n++ }
			END { print n + 0 > "/dev/stderr" }' "$LOG/edges-ref.out" "$LOG/$tag.out" 2> "$LOG/$tag.ndiff"
		ndiff=$(cat "$LOG/$tag.ndiff")
		echo "| $FS | $b | (all) | $(wc -l < "$LOG/edges-ref.out") cases | $ndiff differ, rc $RC, daemon exit $EXIT, sanitizer $(sanitizer "$tag") |"
	done
	;;
fsstress)
	echo "| scenario | procs:ops | fs | build | mode | seed | seconds | fsstress exit | FUSE vs backing | peak RSS (MB) | exit | sanitizer |"
	echo "|---|---|---|---|---|---|---|---|---|---|---|---|"
	for po in "${SIZES[@]}"; do
		for b in "${BNAMES[@]}"; do
			for mode in $MODES; do
				for seed in $SEEDS; do
					tag=$SCEN-$FS-$b-${mode//=/}-$seed-${po//:/x}
					fresh_backing
					start_fs "$b" "$mode" "$tag"; sr=$?
					if [ $sr != 0 ]; then
						echo "| fsstress | $po | $FS | $b | $mode | $seed | $(mount_failed $sr) | | | | | $(sanitizer "$tag") |"
						continue
					fi
					timed "$tag" "$FSSTRESS -d $ROOT/fss -p ${po%:*} -n ${po#*:} -s $seed"
					t=$T rc=$RC
					if [ "$FS" = memfs_ll ]; then
						cmp="n/a (no backing)"
					else
						timed "$tag-cmp" "$REN compare $ROOT/fss $BACK/fss"
						cmp=$(head -1 "$LOG/$tag-cmp.out")
						[ $RC = 0 ] || cmp="rc $RC $cmp"
					fi
					stop_fs
					# a crashed daemon can take the runner with it: its log
					# goes to the job log too, not only to the artifact
					if [ "$EXIT" != 0 ]; then
						echo "== $tag: daemon exit $EXIT, log tail" >&2
						tail -40 "$LOG/$tag.daemon" >&2
						for f in "$SAN/$tag".*; do
							[ -e "$f" ] && { echo "== $f" >&2; head -80 "$f" >&2; }
						done
					fi
					echo "| fsstress | $po | $FS | $b | $mode | $seed | $t | $rc | $cmp | $HWM | $EXIT | $(sanitizer "$tag") |"
				done
			done
		done
	done
	;;
fio)
	echo "| scenario | numjobs | fs | build | mode | randrw read IOPS | randrw write IOPS | fio errors | verify | peak RSS (MB) | exit | sanitizer |"
	echo "|---|---|---|---|---|---|---|---|---|---|---|---|"
	for nj in "${SIZES[@]}"; do
		for b in "${BNAMES[@]}"; do
			for mode in $MODES; do
				tag=$SCEN-$FS-$b-${mode//=/}-$nj
				fresh_backing
				start_fs "$b" "$mode" "$tag"; sr=$?
				if [ $sr != 0 ]; then
					echo "| fio | $nj | $FS | $b | $mode | $(mount_failed $sr) | | | | | | $(sanitizer "$tag") |"
					continue
				fi
				if [ "$FS" = null ]; then
					target="--filename=$ROOT --size=1g"
				else
					mkdir -p "$ROOT/fio"
					target="--directory=$ROOT/fio --size=64m"
				fi
				timed "$tag-rw" "fio --name=rw $target --rw=randrw --bs=4k --numjobs=$nj --ioengine=psync \
					--runtime=$FIO_SECS --time_based --group_reporting --output-format=json"
				if [ $RC = 0 ]; then
					read -r riops wiops ferr < <(jq -r '.jobs[0] | "\(.read.iops | floor) \(.write.iops | floor) \(.error)"' "$LOG/$tag-rw.out")
				else
					riops="rc $RC $T"; wiops=-; ferr=$(tail -c 150 "$LOG/$tag-rw.err" | tr '\n|' '  ')
				fi
				if [ "$FS" = null ]; then
					ver="n/a"
				else
					timed "$tag-verify" "fio --name=verify --directory=$ROOT/fio --size=16m --rw=randwrite --bs=4k \
						--numjobs=$nj --ioengine=psync --verify=crc32c --do_verify=1 --verify_fatal=1 \
						--group_reporting --output-format=json"
					ver="rc $RC, $T s"
					[ $RC = 0 ] || ver="$ver: $(grep -m1 -i 'verify\|error' "$LOG/$tag-verify.err" | head -c 150 | tr '|' ' ')"
				fi
				stop_fs
				echo "| fio | $nj | $FS | $b | $mode | $riops | $wiops | $ferr | $ver | $HWM | $EXIT | $(sanitizer "$tag") |"
			done
		done
	done
	;;
*)
	note "unknown scenario $SCEN"; exit 2 ;;
esac
exit 0
