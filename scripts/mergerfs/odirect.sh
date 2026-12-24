#!/bin/bash
# O_DIRECT through mergerfs (see .github/workflows/mergerfs-odirect.yml)
#   odirect.sh <iterations> <bin name>...      binaries in /opt/mfs/<name>
# Branch filesystems: a directory on the runner's root fs, ext4 and xfs on
# loop devices, tmpfs. For each: O_DIRECT write/read straight on the branch
# (baseline), then through mergerfs (cache.files=off and full) for each
# binary, plus the buffer addresses mergerfs hands to pwrite64/pread64.
set -u
here=$(dirname "$(readlink -f "$0")")
n=$1
shift
B=/var/tmp/odb
M=/var/tmp/odm
sudo mkdir -p $B $M

echo "### block devices"
lsblk -d -o NAME,MODEL,TRAN,LOG-SEC,PHY-SEC 2> /dev/null | grep -v loop
for q in /sys/block/*/queue; do
	d=${q#/sys/block/}; d=${d%/queue}
	case $d in loop*|ram*) continue ;; esac
	echo "$d: dma_alignment=$(cat $q/dma_alignment 2> /dev/null) logical_block_size=$(cat $q/logical_block_size)"
done

setup() {
	case $1 in
	rootdir)
		sudo mkdir -p $B/rootdir
		echo $B/rootdir
		;;
	ext4loop | xfsloop)
		sudo truncate -s 512M $B/$1.img
		if [ $1 = ext4loop ]; then sudo mkfs.ext4 -q -F $B/$1.img; else sudo mkfs.xfs -q -f $B/$1.img; fi
		sudo mkdir -p $B/$1
		sudo mount -o loop $B/$1.img $B/$1
		echo $B/$1
		;;
	tmpfs)
		sudo mkdir -p $B/tmpfs
		sudo mount -t tmpfs -o size=256m tmpfs $B/tmpfs
		echo $B/tmpfs
		;;
	esac
}

for fs in rootdir ext4loop xfsloop tmpfs; do
	dir=$(setup $fs)
	dev=$(findmnt -n -o SOURCE --target "$dir")
	extra=""
	case $dev in /dev/loop*) extra="dma_alignment=$(cat /sys/block/${dev#/dev/}/queue/dma_alignment) logical_block_size=$(cat /sys/block/${dev#/dev/}/queue/logical_block_size)" ;; esac
	echo "### $fs ($dev $extra)"
	sudo mkdir -p "$dir/b1" "$dir/b2"
	echo "branch directly: $(sudo python3 "$here/odirect.py" "$dir/b1" "$n")"
	for name in "$@"; do
		for cf in off full; do
			sudo mkdir -p $M/m
			sudo rm -f "$dir"/b1/odirect.bin "$dir"/b2/odirect.bin
			sudo /opt/mfs/$name -f -o "cache.files=$cf,minfreespace=1M" "$dir/b1:$dir/b2" $M/m > /tmp/od-$name.log 2>&1 &
			for i in $(seq 100); do grep -q " $M/m fuse" /proc/self/mounts && break; sleep 0.1; done
			pid=$(pgrep -n -f "/opt/mfs/$name -f -o cache.files=$cf")
			echo "$name cache.files=$cf: $(sudo python3 "$here/odirect.py" $M/m "$n")"
			# buffer addresses passed to pwrite64/pread64 on the branch file
			sudo timeout 20 strace -f -qq -e raw=pwrite64,pread64 -e trace=pwrite64,pread64 -p "$pid" -o /tmp/od-strace.txt &
			sleep 1
			sudo python3 "$here/odirect.py" $M/m 4 > /dev/null
			sleep 0.5
			sudo pkill -f "strace -f -qq -e raw" ; sleep 0.5
			sudo python3 - /tmp/od-strace.txt <<-'EOF'
				import re, sys
				addrs = [int(m.group(2), 16) for m in re.finditer(r"(pwrite64|pread64)\(0x[0-9a-f]+, (0x[0-9a-f]+), 0x1000", open(sys.argv[1]).read())]
				print("    mergerfs buffers: %d calls, addr %% 4096 = %s, addr %% 512 = %s" % (
				    len(addrs), sorted({a % 4096 for a in addrs}), sorted({a % 512 for a in addrs})))
			EOF
			sudo umount $M/m 2> /dev/null || sudo umount -l $M/m
			wait 2> /dev/null
		done
	done
	case $fs in rootdir) ;; *) sudo umount "$dir" ;; esac
done
