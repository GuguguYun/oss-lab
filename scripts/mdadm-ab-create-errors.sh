#!/bin/bash
# Make "mdadm --create" fail on the error paths after create_mddev() and
# report, per case, the md devices that are left behind, their array_state
# and how many member devices they still hold. Run as root with MD and SIDE.
#   mdadm-ab-create-errors.sh [modes]     modes: "default names" (default)
# "names" runs every case again with "CREATE names=yes" (md_<name> devices).
set -u
MD=${MD:-/usr/sbin/mdadm}
MODES=${1:-default names}
export MDADM_NO_SYSTEMCTL=1
IMG=/mnt/ab-err
mkdir -p "$IMG"
OUT=$PWD
DETAILS=$OUT/$SIDE.details.txt
: > "$DETAILS"

command -v dmsetup > /dev/null || apt-get install -y -qq dmsetup > /dev/null
modprobe dm-mod 2> /dev/null
modprobe dm-zero 2> /dev/null

{
	echo "kernel $(uname -r)"
	for p in /sys/module/md_mod/parameters/*; do
		echo "md_mod $(basename "$p")=$(cat "$p" 2> /dev/null)"
	done
	echo "dm targets: $(dmsetup targets | awk '{print $1}' | tr '\n' ' ')"
} >> "$DETAILS"

newloop() {
	truncate -s "$2" "$IMG/$1.img"
	losetup -f --show "$IMG/$1.img"
}
mds() {
	local d
	for d in /sys/block/md*; do
		[ -e "$d" ] && basename "$d"
	done | sort
}
zero_all() {
	local d
	for d in "$@"; do
		"$MD" --zero-superblock --force "$d" > /dev/null 2>&1
		wipefs -a -q "$d" > /dev/null 2>&1
	done
}

L0=$(newloop l0 64M)
L1=$(newloop l1 64M)
L2=$(newloop l2 64M)
L3=$(newloop l3 64M)
L4=$(newloop l4 64M)
L5=$(newloop l5 64M)
B0=$(newloop b0 3G)
B1=$(newloop b1 3G)

# E: writes of the 1.2 superblock (4K) fail. Z: they are dropped, so the
# kernel reads back zeroes and refuses the disk in ADD_NEW_DISK.
sz=$(blockdev --getsz "$L3")
printf '0 8 linear %s 0\n8 8 error\n16 %s linear %s 16\n' "$L3" $((sz - 16)) "$L3" |
	dmsetup create mdab-err
E=/dev/mapper/mdab-err
Z=
if dmsetup targets | grep -q '^zero'; then
	printf '0 8 linear %s 0\n8 8 zero\n16 %s linear %s 16\n' "$L4" $((sz - 16)) "$L4" |
		dmsetup create mdab-zero && Z=/dev/mapper/mdab-zero
fi
udevadm settle

# fork() that always fails, for the --write-zeroes case
printf '#include <errno.h>\n#include <unistd.h>\npid_t fork(void) { errno = EAGAIN; return -1; }\n' > "$IMG/nofork.c"
gcc -shared -fPIC -o "$IMG/nofork.so" "$IMG/nofork.c"
PRE=()

[ "$SIDE" = base ] && {
	echo "| side | mode | case | create rc | expected error | md devices left | array_state | member devices still held |"
	echo "|---|---|---|---|---|---|---|---|"
}

# run_case <case> <expected error> <create args...>
run_case() {
	local name=$1 expect=$2 before after left m states held rc saw
	shift 2
	udevadm settle
	before=$(mds)
	"${PRE[@]}" "$MD" --create "${CONFARG[@]}" "$@" > /dev/null 2> "$OUT/err.txt"
	rc=$?
	udevadm settle
	sleep 1
	after=$(mds)
	left=$(comm -13 <(echo "$before") <(echo "$after") | grep . | tr '\n' ' ')
	saw=no
	grep -q -- "$expect" "$OUT/err.txt" && saw=yes
	states=
	held=0
	for m in $left; do
		states+="$m=$(cat /sys/block/$m/md/array_state 2> /dev/null) "
		held=$((held + $(ls /sys/block/$m/slaves 2> /dev/null | wc -l)))
	done
	echo "| $SIDE | $MODE | $name | $rc | $saw | $(echo $left | wc -w) | ${states:--} | $held |"
	{
		echo "== $SIDE $MODE $name: mdadm --create $*"
		sed 's/^/   /' "$OUT/err.txt"
		echo "   left: ${left:-none}"
		for m in $left; do
			echo "   $m slaves: $(ls /sys/block/$m/slaves 2> /dev/null | tr '\n' ' ')"
		done
	} >> "$DETAILS"
	# clean up so that the next case starts from scratch
	for m in $left; do
		"$MD" --stop /dev/$m > /dev/null 2>&1
		[ -e /sys/block/$m/md/array_state ] &&
			echo clear > /sys/block/$m/md/array_state 2> /dev/null
	done
	udevadm settle
	zero_all "$L2" "$L5" "$B0" "$B1" "$E" ${Z:+"$Z"}
	udevadm settle
}

for MODE in $MODES; do
	CONFARG=()
	if [ "$MODE" = names ]; then
		printf 'CREATE names=yes\n' > "$IMG/names.conf"
		CONFARG=(--config="$IMG/names.conf")
	fi
	zero_all "$L0" "$L1"
	"$MD" --create "${CONFARG[@]}" /dev/md/busy --run -l1 -n2 "$L0" "$L1" > /dev/null 2>&1
	udevadm settle

	run_case name-in-use "in use already" \
		/dev/md/busy --run -l1 -n2 "$L2" "$L5"
	echo "   busy array after name-in-use: $(cat /proc/mdstat | grep -A1 "$(basename "$(readlink -f /dev/md/busy)")" | tr '\n' ' ')" >> "$DETAILS"

	run_case init_super "data-offset not support" \
		/dev/md/e2 --run -e0.90 --data-offset=1M -l1 -n2 "$L2" "$L5"

	run_case bitmap-chunk "bitmap chunk size not supported" \
		/dev/md/e3 --run -e0.90 --bitmap=internal --bitmap-chunk=4K -l1 -n2 "$B0" "$B1"

	run_case write-metadata "Failed to write metadata" \
		/dev/md/e4 --run -e1.2 -l1 -n2 "$L2" "$E"

	if [ -n "$Z" ]; then
		run_case add_new_disk "ADD_NEW_DISK for" \
			/dev/md/e5 --run -e1.2 -l1 -n2 "$L2" "$Z"
	else
		echo "| $SIDE | $MODE | add_new_disk | skipped (no dm zero target) | | | | |"
	fi

	# rc 124: mdadm still waits for the zeroing process after 30 s
	PRE=(timeout 30 env LD_PRELOAD="$IMG/nofork.so" ASAN_OPTIONS=verify_asan_link_order=0)
	run_case write-zeroes-fork "Could not fork to zero disks" \
		/dev/md/e8 --run -e1.2 --write-zeroes --assume-clean -l1 -n2 "$L2" "$L5"
	PRE=()

	run_case logical-block-size "Failed to set logical_block_size" \
		/dev/md/e6 --run -e1.2 --logical-block-size=512 -l1 -n2 "$L2" "$L5"

	# RUN_ARRAY fails when the raid10 personality cannot be loaded
	if modprobe -r raid10 2> /dev/null; then
		echo "install raid10 /bin/false" > /etc/modprobe.d/zz-mdab-no-raid10.conf
		run_case run_array "RUN_ARRAY failed" \
			/dev/md/e7 --run -l10 -n2 "$L2" "$L5"
		rm -f /etc/modprobe.d/zz-mdab-no-raid10.conf
		modprobe raid10
	else
		echo "| $SIDE | $MODE | run_array | skipped (raid10 in use) | | | | |"
	fi

	"$MD" --stop /dev/md/busy > /dev/null 2>&1
	udevadm settle
done

"$MD" --stop --scan > /dev/null 2>&1
udevadm settle

cat "$DETAILS"
dmsetup remove mdab-err 2> /dev/null
[ -n "$Z" ] && dmsetup remove mdab-zero 2> /dev/null
zero_all "$L0" "$L1" "$L2" "$L5" "$B0" "$B1"
for d in "$L0" "$L1" "$L2" "$L3" "$L4" "$L5" "$B0" "$B1"; do
	losetup -d "$d"
done
rm -f "$IMG"/*.img "$IMG/names.conf" "$IMG"/nofork.* "$OUT/err.txt"
