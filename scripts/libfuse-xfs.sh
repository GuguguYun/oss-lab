#!/bin/bash
# xfstests against the libfuse passthrough example daemons, following
# libfuse's xfstests/README.md (FSTYP=fuse, mount.fuse.passthrough).
#
#   libfuse-xfs.sh deps
#       packages to build and run libfuse and xfstests
#   libfuse-xfs.sh build <owner/repo> <ref> <xfstests git url> <xfstests ref>
#       libfuse in /opt/lf/{asan,plain} (clang; ASan+UBSan and -O2), xfstests
#       in /opt/xfstests
#   libfuse-xfs.sh setup <daemon> <build> <extra mount options>
#       test users, source and mount directories, mount helper, local.config
#   libfuse-xfs.sh list <groups> <exclude groups> <shard> <shards>
#       tests of the groups (generic only), one shard of them
#   libfuse-xfs.sh run <test list file> <per-test timeout s> <budget min>
#       ./check with the hang watchdog, then collect logs in $LOGDIR
set -u

here=$(dirname "$(readlink -f "$0")")
LOGDIR=/var/tmp/lfxfs
XFS=/opt/xfstests

deps() {
	local pkgs=(meson ninja-build clang llvm pkg-config libudev-dev liburing-dev
		libsystemd-dev systemd-dev python3 gdb zstd
		acl attr automake bc dbench dump e2fsprogs fio gawk gcc git indent
		libacl1-dev libaio-dev libcap-dev libgdbm-dev libtool libtool-bin
		libuuid1 lvm2 make psmisc quota sed uuid-dev uuid-runtime xfsprogs
		sqlite3 libgdbm-compat-dev xfslibs-dev)
	sudo apt-get update -q
	sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -q "${pkgs[@]}" > /tmp/apt.log 2>&1 ||
		{ tail -50 /tmp/apt.log; exit 1; }
}

fetch() {
	local url=$1 ref=$2 dir=$3
	git init -q "$dir"
	git -C "$dir" fetch -q --depth 1 "$url" "$ref"
	git -C "$dir" checkout -q FETCH_HEAD
}

build() {
	local repo=$1 ref=$2 xurl=$3 xref=$4 b args
	sudo mkdir -p /opt/lf $XFS
	sudo chown "$(id -u):$(id -g)" /opt/lf $XFS
	fetch "https://github.com/$repo.git" "$ref" /opt/lf/src
	git -C /opt/lf/src log -1 --format='libfuse: %H %s'
	for b in asan plain; do
		args=(--buildtype=debugoptimized -Dtests=false
			-Dc_args=-fno-omit-frame-pointer -Dcpp_args=-fno-omit-frame-pointer)
		[ $b = asan ] && args+=(-Db_sanitize=address,undefined -Db_lundef=false)
		CC=clang CXX=clang++ meson setup "${args[@]}" /opt/lf/$b /opt/lf/src \
			> /opt/lf/$b-meson.log 2>&1 || { tail -50 /opt/lf/$b-meson.log; exit 1; }
		ninja -C /opt/lf/$b > /opt/lf/$b-ninja.log 2>&1 ||
			{ tail -80 /opt/lf/$b-ninja.log; exit 1; }
		ls -l /opt/lf/$b/example/passthrough /opt/lf/$b/example/passthrough_ll \
			/opt/lf/$b/example/passthrough_hp /opt/lf/$b/example/passthrough_fh || exit 1
	done
	fetch "$xurl" "$xref" $XFS
	git -C $XFS log -1 --format='xfstests: %H %s'
	make -C $XFS -j"$(nproc)" > /opt/lf/xfstests-make.log 2>&1 ||
		{ tail -80 /opt/lf/xfstests-make.log; exit 1; }
	ls $XFS/tests/generic/group.list > /dev/null || exit 1
}

setup() {
	local daemon=$1 build=$2 extra=$3 sym
	for u in fsgqa 123456-fsgqa fsgqa2; do
		id "$u" > /dev/null 2>&1 || sudo useradd -m "$u"
	done
	getent group fsgqa > /dev/null || sudo groupadd fsgqa
	sudo mkdir -p /mnt/src/test /mnt/src/scratch /mnt/test /mnt/scratch \
		$LOGDIR/asan $LOGDIR/cores $LOGDIR/out $LOGDIR/hangs
	sudo chmod 1777 /mnt/src/test /mnt/src/scratch
	sudo install -m 755 /opt/lf/src/xfstests/mount.fuse.passthrough /sbin/
	sudo install -m 755 "$here/libfuse-xfs-daemon.sh" /usr/local/sbin/libfuse-xfs-daemon
	sym=$(command -v llvm-symbolizer || ls /usr/bin/llvm-symbolizer-* 2>/dev/null | head -1)
	sudo tee /etc/libfuse-xfs.conf > /dev/null <<-EOF
	KIND=$daemon
	BIN=/opt/lf/$build/example/$daemon
	LOGDIR=$LOGDIR
	EXTRA_OPTS=$extra
	ASAN_OPTIONS=log_path=$LOGDIR/asan/asan:detect_leaks=1:handle_abort=1:exitcode=66:print_summary=1
	UBSAN_OPTIONS=log_path=$LOGDIR/asan/ubsan:print_stacktrace=1:halt_on_error=0
	LSAN_OPTIONS=suppressions=/opt/lf/src/test/lsan_suppress.txt
	ASAN_SYMBOLIZER_PATH=$sym
	EOF
	cat /etc/libfuse-xfs.conf
	{
		cat /opt/lf/src/xfstests/local.config
		echo "export PASSTHROUGH_PATH=/usr/local/sbin/libfuse-xfs-daemon"
	} | sudo tee $XFS/local.config > /dev/null
	sudo sysctl -q -w kernel.core_pattern=$LOGDIR/cores/core.%e.%p
	sudo sysctl -q -w kernel.sysrq=1
	sudo modprobe fuse
	uname -r
	ls -l /dev/fuse
}

list() {
	local groups=$1 xgroups=$2 shard=$3 shards=$4
	awk -v inc=" $groups " -v exc=" $xgroups " -v shard="$shard" -v shards="$shards" '
		/^#/ || NF < 2 { next }
		{
			want = 0
			for (i = 2; i <= NF; i++) {
				if (index(exc, " " $i " ")) next
				if (index(inc, " " $i " ")) want = 1
			}
			if (want && n++ % shards == shard) print "generic/" $1
		}' $XFS/tests/generic/group.list
}

run() {
	local tests=$1 timeout=$2 budget=$3 rc
	sudo rm -rf $XFS/results
	sudo "$here/libfuse-xfs-watch.sh" "$timeout" &
	echo $! > /tmp/watch.pid
	cd $XFS || exit 1
	# shellcheck disable=SC2046 # a few hundred test names
	sudo timeout --signal=INT --kill-after=5m "${budget}m" ./check -R xunit $(cat "$tests") 2>&1 |
		tee /tmp/check.out
	rc=${PIPESTATUS[0]}
	sudo cp /tmp/check.out $LOGDIR/check.out
	echo "check exit status: $rc"
	echo "$rc" | sudo tee $LOGDIR/check-exit > /dev/null
	sudo kill "$(cat /tmp/watch.pid)" 2> /dev/null
	sleep 2
	# daemons still alive after check returned (mounts left or unmount hangs)
	{
		findmnt -rn -o TARGET,SOURCE,FSTYPE | grep fuse
		echo "--- daemons"
		pgrep -a -f '^/opt/lf/' || true
	} | sudo tee $LOGDIR/leftover.txt
	sudo dmesg > /tmp/dmesg.txt; sudo mv /tmp/dmesg.txt $LOGDIR/dmesg.txt
	# backtraces of core dumps, the cores themselves stay on the runner
	for c in $LOGDIR/cores/core*; do
		[ -f "$c" ] || continue
		exe=$(file "$c" | sed -n "s/.*execfn: '\([^']*\)'.*/\1/p")
		sudo gdb -batch -nx -ex 'info threads' -ex 'thread apply all bt' "${exe:-}" "$c" 2>&1 |
			sudo tee "$c.bt.txt" > /dev/null
	done
	sudo cp -a $XFS/results $LOGDIR/results 2> /dev/null
	sudo chown -R "$(id -u):$(id -g)" $LOGDIR
	return 0
}

cmd=$1
shift
"$cmd" "$@"
