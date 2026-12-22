#!/bin/bash
# "mdadm --create /dev/md/<name>" where <name> belongs to another array:
# count the md devices left behind and the "Fail to create" errors printed
# by the next, successful create. Run as root with MD and SIDE set.
#   mdadm-ab-create-in-use.sh [attempts]
set -u
MD=${MD:-/usr/sbin/mdadm}
N=${1:-20}
export MDADM_NO_SYSTEMCTL=1
IMG=/mnt/ab-img
mkdir -p "$IMG"
L=()
for i in 0 1 2 3; do
	truncate -s 32M "$IMG/d$i.img"
	L+=("$(losetup -f --show "$IMG/d$i.img")")
done
nmd() { ls -d /sys/block/md* 2> /dev/null | wc -l; }

"$MD" --create /dev/md/name --run -l1 -n2 "${L[0]}" "${L[1]}" 2> /dev/null
udevadm settle
before=$(nmd)
rejected=0
for i in $(seq 1 "$N"); do
	"$MD" --create /dev/md/name --run -l1 -n2 "${L[2]}" "${L[3]}" 2> err1.txt || rejected=$((rejected + 1))
done
udevadm settle
sleep 1
left=$(($(nmd) - before))
states=$(for d in /sys/block/md*; do echo -n "$(basename "$d")=$(cat "$d/md/array_state" 2> /dev/null) "; done)
"$MD" --create /dev/md/other --run -l1 -n2 "${L[2]}" "${L[3]}" 2> err2.txt
rc=$?
fails=$(grep -c 'Fail to create' err2.txt)
[ "$SIDE" = base ] && {
	echo "| side | rejected creates | md devices left behind | next create rc | \"Fail to create\" lines in next create |"
	echo "|---|---|---|---|---|"
}
echo "| $SIDE | $rejected / $N | $left | $rc | $fails |"
echo "md devices after the rejected creates: $states"
echo "--- stderr of the last rejected create:"; cat err1.txt
echo "--- stderr of the next create:"; cat err2.txt
"$MD" --stop --scan > /dev/null 2>&1
udevadm settle
for d in "${L[@]}"; do
	"$MD" --zero-superblock "$d" > /dev/null 2>&1
	losetup -d "$d"
done
rm -f "$IMG"/d*.img err1.txt err2.txt
