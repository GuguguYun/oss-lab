#!/bin/bash
# PASSTHROUGH_PATH for libfuse's xfstests/mount.fuse.passthrough, which runs
#   <EXTRA_BIN_OPTIONS> -o fsname=DEV,allow_other,dev [SOURCE] MNT -o MNTOPTS
# Starts the daemon named in /etc/libfuse-xfs.conf in the foreground under a
# supervisor that records how it exits (daemons.log and /dev/kmsg). The
# supervisor leaves the cgroup of the caller, so the systemd scope check puts
# each test in does not take the daemon down with the test, and the daemon
# lives until its unmount as one started by mount(8) would. Returns once MNT
# is mounted, or with the daemon's output when it died first.
#
# passthrough_hp takes SOURCE as an argument, passthrough_ll as -o source=,
# passthrough and passthrough_fh mirror / and get it through the subdir module.
set -u
. /etc/libfuse-xfs.conf
export ASAN_OPTIONS UBSAN_OPTIONS LSAN_OPTIONS ASAN_SYMBOLIZER_PATH

flags=() opts=() pos=()
while [ $# -gt 0 ]; do
	case $1 in
	-o)	shift
		[ -n "${1-}" ] && opts+=("$1")
		[ $# -gt 0 ] && shift ;;
	-o?*)	opts+=("${1#-o}"); shift ;;
	-*)	flags+=("$1"); shift ;;
	*)	pos+=("$1"); shift ;;
	esac
done
mnt=${pos[-1]}
src=
[ ${#pos[@]} -ge 2 ] && src=${pos[0]}
o=$(IFS=,; echo "${opts[*]}")
[ -n "$EXTRA_OPTS" ] && o+=",$EXTRA_OPTS"
fsname=$(tr , '\n' <<< "$o" | sed -n 's/^fsname=//p' | head -1)

case $KIND in
passthrough_hp)	cmd=("$BIN" "${flags[@]}" --foreground -o "$o" "$src" "$mnt") ;;
passthrough_ll)	cmd=("$BIN" "${flags[@]}" -f -o "$o${src:+,source=$src}" "$mnt") ;;
*)		cmd=("$BIN" "${flags[@]}" -f -o "$o${src:+,modules=subdir,subdir=$src}" "$mnt") ;;
esac

id=$(date +%s%N)
out=$LOGDIR/out/$id.log

note() {
	echo "$(date '+%F %T') $*" >> "$LOGDIR/daemons.log"
	echo "libfuse-xfs: $*" > /dev/kmsg 2> /dev/null
}

(
	cg=/sys/fs/cgroup/libfuse-xfs
	[ -d $cg ] || mkdir $cg 2> /dev/null
	echo $BASHPID > $cg/cgroup.procs 2> /dev/null
	cd /
	ulimit -c unlimited
	"${cmd[@]}" < /dev/null >> "$out" 2>&1 &
	pid=$!
	echo $pid > "$out.pid"
	note "start pid=$pid test=${seqnum:-?} mnt=$mnt cmd=${cmd[*]}"
	wait $pid
	rc=$?
	note "exit pid=$pid rc=$rc test=$(cat "$LOGDIR/current" 2> /dev/null) mnt=$mnt"
) < /dev/null > /dev/null 2>&1 &

for _ in $(seq 1 600); do
	[ "$(findmnt -rn -M "$mnt" -o SOURCE 2> /dev/null | tail -1)" = "$fsname" ] && exit 0
	pid=$(cat "$out.pid" 2> /dev/null)
	if [ -n "$pid" ] && ! kill -0 "$pid" 2> /dev/null; then
		cat "$out" >&2
		exit 1
	fi
	sleep 0.1
done
echo "libfuse-xfs-daemon: $mnt not mounted after 60 s" >&2
cat "$out" >&2
exit 1
