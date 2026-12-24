#!/bin/bash
# gocryptfs exploration on a GitHub runner (see .github/workflows/gocryptfs-explore.yml)
#
#   explore.sh deps                            packages, user "tester", scripts to /opt/gcscripts
#   explore.sh build <repo> <ref> <name>       -> /opt/gc/<name>, /opt/gc/<name>-race
#   explore.sh diff <bin> <mode> <seeds> <steps> <outdir> [config...]
#       mode: user (gocryptfs and the test run as user "tester"),
#             root (both as root), rootother (gocryptfs as root with -allow_other,
#             test as "tester")
#   explore.sh scen <bin> <race bin> <outdir>   real-world workloads as "tester"
#   explore.sh pjd <bin> <outdir>               pjdfstest on ext4 and on gocryptfs (root)
set -u
here=/opt/gcscripts
PW=/tmp/gc-pw
FSX=/opt/xfstests/ltp/fsx
FSSTRESS=/opt/xfstests/ltp/fsstress

# label|init options|mount options
CONFIGS=(
	"default||"
	"plaintextnames|-plaintextnames|"
	"aessiv|-aessiv|"
	"xchacha|-xchacha|"
	"longnamemax62|-longnamemax 62|"
	"detnames|-deterministic-names|"
	"raw64off|-raw64=false|"
	"sharedstorage||-sharedstorage"
	"kernel_cache||-kernel_cache"
	"noprealloc||-noprealloc"
	"readdirplus||-readdirplus"
	"gocrypto||-openssl false"
	"serialize_reads||-serialize_reads"
)

deps() {
	sudo apt-get update -qq
	sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
		fuse3 libssl-dev pkg-config git rsync sqlite3 attr acl \
		autoconf automake libtool libtool-bin make gcc libacl1-dev libaio-dev \
		uuid-dev xfslibs-dev libgdbm-dev liburing-dev perl > /tmp/apt.log 2>&1 ||
		{ tail -40 /tmp/apt.log; exit 1; }
	echo 'user_allow_other' | sudo tee -a /etc/fuse.conf > /dev/null
	id tester > /dev/null 2>&1 || sudo useradd -m tester
	echo "test-password" > $PW
	chmod 644 $PW
	sudo mkdir -p /opt/gcscripts
	sudo cp "$(dirname "$(readlink -f "$0")")"/* /opt/gcscripts/
	sudo chmod -R a+rX /opt/gcscripts
	# fsx and fsstress from xfstests
	sudo mkdir -p /opt/xfstests
	sudo chown "$(id -u)" /opt/xfstests
	git clone -q --depth 1 https://git.kernel.org/pub/scm/fs/xfs/xfstests-dev.git /opt/xfstests
	make -C /opt/xfstests -j"$(nproc)" > /tmp/xfstests-make.log 2>&1 || { tail -40 /tmp/xfstests-make.log; exit 1; }
	ls -l $FSX $FSSTRESS
	sudo chmod -R a+rX /opt/xfstests
}

build() {
	local repo=$1 ref=$2 name=$3 dir=/tmp/gcbuild/$3
	mkdir -p "$dir"
	git clone -q "https://github.com/$repo.git" "$dir/src"
	git -C "$dir/src" checkout -q "$ref"
	git -C "$dir/src" log -1 --format="$name: %H %s"
	(cd "$dir/src" && ./build.bash > "$dir/build.log" 2>&1) || { tail -30 "$dir/build.log"; exit 1; }
	(cd "$dir/src" && go build -race -o gocryptfs-race . > "$dir/build-race.log" 2>&1) ||
		{ tail -30 "$dir/build-race.log"; exit 1; }
	sudo mkdir -p /opt/gc
	sudo install -m 755 "$dir/src/gocryptfs" "/opt/gc/$name"
	sudo install -m 755 "$dir/src/gocryptfs-race" "/opt/gc/$name-race"
	"/opt/gc/$name" -version
}

# as <user|root|self> <cmd...>
as() {
	local who=$1
	shift
	case $who in
	self) "$@" ;;
	root) sudo "$@" ;;
	*) sudo -u "$who" "$@" ;;
	esac
}

mounted() {
	grep -q " $1 fuse" /proc/self/mounts
}

# gcmount <bin> <who> <cipher> <mnt> <initopts> <mountopts> <log>
gcmount() {
	local bin=$1 who=$2 c=$3 m=$4 io=$5 mo=$6 log=$7 i
	as "$who" mkdir -p "$c" "$m"
	# shellcheck disable=SC2086
	as "$who" "$bin" -init -q -scryptn 10 -passfile $PW $io "$c" > "$log.init" 2>&1 ||
		{ cat "$log.init"; return 1; }
	# shellcheck disable=SC2086
	as "$who" "$bin" -fg -nosyslog -passfile $PW $mo "$c" "$m" >> "$log" 2>&1 &
	for i in $(seq 100); do
		mounted "$m" && return 0
		sleep 0.1
	done
	echo "mount of $m did not come up"
	cat "$log"
	return 1
}

# gcumount <who> <mnt>
gcumount() {
	local who=$1 m=$2 i
	as "$who" fusermount3 -u "$m" 2> /dev/null || as "$who" fusermount3 -u -z "$m"
	for i in $(seq 50); do
		mounted "$m" || return 0
		sleep 0.1
	done
}

diff_cmd() {
	local bin=$1 mode=$2 seeds=$3 steps=$4 out=$5
	shift 5
	local want=("$@") cfg label io mo gcwho testwho rootflag seed base n=0
	mkdir -p "$out"
	sudo mkdir -p /tmp/gcd
	sudo chmod 1777 /tmp/gcd
	case $mode in
	user) gcwho=tester testwho=tester rootflag="" ;;
	root) gcwho=root testwho=root rootflag="--root" ;;
	rootother) gcwho=root testwho=tester rootflag="" ;;
	esac
	for cfg in "${CONFIGS[@]}"; do
		IFS='|' read -r label io mo <<< "$cfg"
		if [ ${#want[@]} -gt 0 ] && ! printf '%s\n' "${want[@]}" | grep -qx "$label"; then
			continue
		fi
		[ $mode = rootother ] && mo="$mo -allow_other"
		for seed in $(seq 1 "$seeds"); do
			base=/tmp/gcd/$mode-$label-$seed
			sudo rm -rf "$base"
			sudo mkdir -p "$base"
			sudo chmod 755 "$base"
			[ $gcwho != root ] && sudo chown "$gcwho" "$base"
			gcmount "$bin" "$gcwho" "$base/c" "$base/m" "$io" "$mo" "/tmp/gcd/gc-$mode-$label.log" || continue
			sudo mkdir -p "$base/ref"
			case $mode in
			user) sudo chown tester "$base/ref" ;;
			rootother) sudo chmod 777 "$base/ref" "$base/m" ;;
			esac
			as "$testwho" python3 "$here/diff.py" run "$base/ref" "$base/m" "$seed" "$steps" \
				"$mode/$label" "/tmp/gcd/$mode.jsonl" $rootflag
			gcumount "$gcwho" "$base/m"
			sudo rm -rf "$base"
			n=$((n + 1))
		done
	done
	sudo cp /tmp/gcd/$mode.jsonl /tmp/gcd/gc-$mode-*.log "$out/" 2> /dev/null
	sudo chown -R "$(id -u)" "$out"
	echo "$n sequences"
}

check_log() {
	# panics, data races, warnings from gocryptfs logs
	grep -H -n -i -E "panic|DATA RACE|warn|BUG|corrupt|fatal" "$@" 2> /dev/null | head -60
}

scen() {
	local bin=$1 race=$2 out=$3
	sudo rm -rf /tmp/gcs /tmp/gcr
	sudo mkdir -p /tmp/gcs /tmp/gcr
	sudo chown tester /tmp/gcs /tmp/gcr
	tar -C / -cf /tmp/gcs-src.tar usr/include usr/share/doc 2> /dev/null
	sudo mv /tmp/gcs-src.tar /tmp/gcs/src.tar
	sudo chmod 644 /tmp/gcs/src.tar
	sudo -u tester bash $here/explore.sh scen_user "$bin" "$race" /tmp/gcs/out
	mkdir -p "$out"
	sudo cp -r /tmp/gcs/out/. "$out/"
	sudo chown -R "$(id -u)" "$out"
}

# runs as "tester"
scen_user() {
	local bin=$1 race=$2 out=$3 m=/tmp/gcs/m c=/tmp/gcs/c rc args jm
	cd /tmp || return 1
	mkdir -p "$out"
	gcmount "$race" self $c $m "" "" "$out/gc-race.log" || return 1

	echo "### fsx (mmap and plain I/O)"
	for args in "-N 30000" "-N 30000 -W -R" "-N 20000 -l 4194304 -o 262144" "-N 20000 -W -R -l 1048576 -o 65536"; do
		# shellcheck disable=SC2086
		$FSX $args -S 7 $m/fsx.$RANDOM > "$out/fsx.log" 2>&1
		rc=$?
		echo "fsx $args: rc=$rc $(tail -1 "$out/fsx.log")"
		[ $rc -ne 0 ] && tail -30 "$out/fsx.log"
	done

	echo "### fsstress (8 procs, race-detector build of gocryptfs)"
	mkdir -p $m/st
	timeout 600 $FSSTRESS -d $m/st -n 3000 -p 8 -s 11 > "$out/fsstress.log" 2>&1
	echo "fsstress rc=$? $(tail -2 "$out/fsstress.log" | tr '\n' ' ')"

	echo "### git"
	git clone -q https://github.com/rfjakob/gocryptfs.git $m/repo > "$out/git.log" 2>&1
	echo "git clone rc=$?"
	(cd $m/repo && git fsck --full > "$out/git-fsck.log" 2>&1; echo "git fsck rc=$?"
		git gc -q --aggressive > "$out/git-gc.log" 2>&1; echo "git gc rc=$?"
		git fsck --full >> "$out/git-fsck.log" 2>&1; echo "git fsck after gc rc=$?"
		git status --porcelain | head -5)

	echo "### tar round trip (/usr/include, /usr/share/doc)"
	mkdir -p $m/tar /tmp/gcs/reftar
	tar -C $m/tar -xf /tmp/gcs/src.tar 2> "$out/tar-x.log"
	echo "tar x rc=$?"
	tar -C /tmp/gcs/reftar -xf /tmp/gcs/src.tar 2> /dev/null
	diff -r --no-dereference /tmp/gcs/reftar $m/tar > "$out/tar-diff.log" 2>&1
	echo "tar diff rc=$? lines=$(wc -l < "$out/tar-diff.log")"
	head -10 "$out/tar-diff.log"

	echo "### rsync -aHX round trip"
	rsync -aHX /tmp/gcs/reftar/ $m/rs/ > "$out/rsync.log" 2>&1
	echo "rsync rc=$?"
	rsync -naHXci --delete /tmp/gcs/reftar/ $m/rs/ > "$out/rsync-check.log" 2>&1
	echo "rsync -c check: rc=$? changed=$(grep -c . "$out/rsync-check.log")"
	head -10 "$out/rsync-check.log"

	echo "### sqlite (WAL and rollback journal)"
	for jm in wal delete; do
		python3 "$here/sqlite_wl.py" $m/db-$jm.sqlite $jm > "$out/sqlite-$jm.log" 2>&1
		echo "sqlite $jm on gocryptfs: $(tail -1 "$out/sqlite-$jm.log")"
		python3 "$here/sqlite_wl.py" /tmp/gcs/db-$jm.sqlite $jm > "$out/sqlite-$jm-ref.log" 2>&1
		echo "sqlite $jm on ext4:      $(tail -1 "$out/sqlite-$jm-ref.log")"
	done

	echo "### sparse files: cp (SEEK_DATA/SEEK_HOLE), tar --sparse, rsync --sparse"
	python3 "$here/sparse.py" make $m/sp
	python3 "$here/sparse.py" sums $m/sp > "$out/sp-orig.txt"
	cp -r --sparse=always $m/sp /tmp/gcs/sp-cp-out
	python3 "$here/sparse.py" sums /tmp/gcs/sp-cp-out > "$out/sp-cp-out.txt"
	echo "cp gocryptfs -> ext4: $(diff -q "$out/sp-orig.txt" "$out/sp-cp-out.txt" > /dev/null && echo same || diff "$out/sp-orig.txt" "$out/sp-cp-out.txt")"
	cp -r $m/sp $m/sp-cp-in
	python3 "$here/sparse.py" sums $m/sp-cp-in > "$out/sp-cp-in.txt"
	echo "cp gocryptfs -> gocryptfs: $(diff -q "$out/sp-orig.txt" "$out/sp-cp-in.txt" > /dev/null && echo same || diff "$out/sp-orig.txt" "$out/sp-cp-in.txt")"
	(cd $m && tar --sparse -cf /tmp/gcs/sp.tar sp) && mkdir -p /tmp/gcs/sp-tar && tar -C /tmp/gcs/sp-tar -xf /tmp/gcs/sp.tar
	python3 "$here/sparse.py" sums /tmp/gcs/sp-tar/sp > "$out/sp-tar.txt"
	echo "tar --sparse from gocryptfs: $(diff -q "$out/sp-orig.txt" "$out/sp-tar.txt" > /dev/null && echo same || diff "$out/sp-orig.txt" "$out/sp-tar.txt")"
	rsync -a --sparse $m/sp/ /tmp/gcs/sp-rs/
	python3 "$here/sparse.py" sums /tmp/gcs/sp-rs > "$out/sp-rs.txt"
	echo "rsync --sparse from gocryptfs: $(diff -q "$out/sp-orig.txt" "$out/sp-rs.txt" > /dev/null && echo same || diff "$out/sp-orig.txt" "$out/sp-rs.txt")"

	gcumount self $m
	echo "### gocryptfs -fsck"
	"$bin" -fsck -q -passfile $PW $c > "$out/fsck.log" 2>&1
	echo "fsck rc=$? $(tail -3 "$out/fsck.log" | tr '\n' ' ')"
	echo "### race / panic / warning lines in the gocryptfs log"
	check_log "$out/gc-race.log"
	echo "DATA RACE reports: $(grep -c 'DATA RACE' "$out/gc-race.log")"

	echo "### reverse mode: plain -> -reverse -> rsync copy -> forward mount"
	reverse "$bin" "$out"
}

# runs as "tester"
reverse() {
	local bin=$1 out=$2 p=/tmp/gcr/plain r=/tmp/gcr/rev f=/tmp/gcr/fwd cp=/tmp/gcr/copy f2=/tmp/gcr/fwd2
	mkdir -p $p $r $f $f2
	cp -a /tmp/gcs/reftar/usr/include $p/inc
	python3 "$here/mktree.py" make $p/special
	"$bin" -init -reverse -q -scryptn 10 -passfile $PW $p > "$out/rev-init.log" 2>&1
	"$bin" -reverse -fg -nosyslog -passfile $PW $p $r >> "$out/gc-rev.log" 2>&1 &
	sleep 2
	mounted $r || { echo "reverse mount failed"; cat "$out/gc-rev.log"; return; }
	"$bin" -fg -nosyslog -ro -passfile $PW $r $f >> "$out/gc-fwd.log" 2>&1 &
	sleep 2
	mounted $f || { echo "forward-on-reverse mount failed"; cat "$out/gc-fwd.log"; }
	diff -r --no-dereference $p $f > "$out/rev-diff.log" 2>&1
	echo "plain vs forward(reverse): rc=$? lines=$(wc -l < "$out/rev-diff.log")"
	head -20 "$out/rev-diff.log"
	python3 "$here/mktree.py" compare $p/special $f/special
	rsync -a $r/ $cp/ > "$out/rev-rsync.log" 2>&1
	echo "rsync of reverse view rc=$?"
	"$bin" -fg -nosyslog -ro -passfile $PW $cp $f2 >> "$out/gc-fwd2.log" 2>&1 &
	sleep 2
	diff -r --no-dereference $p $f2 > "$out/rev-diff2.log" 2>&1
	echo "plain vs forward(rsync copy): rc=$? lines=$(wc -l < "$out/rev-diff2.log")"
	head -20 "$out/rev-diff2.log"
	python3 "$here/mktree.py" compare $p/special $f2/special
	echo "-- after changing the plain tree while mounted"
	python3 "$here/mktree.py" mutate $p/special
	sleep 1
	python3 "$here/mktree.py" compare $p/special $f/special
	gcumount self $f2
	gcumount self $f
	gcumount self $r
	check_log "$out/gc-rev.log" "$out/gc-fwd.log" "$out/gc-fwd2.log"
}

pjd() {
	local bin=$1 out=$2 m=/tmp/gcp/m c=/tmp/gcp/c
	mkdir -p "$out"
	out=$(readlink -f "$out")
	if [ ! -x /tmp/pjdfstest/pjdfstest ]; then
		git clone -q https://github.com/pjd/pjdfstest.git /tmp/pjdfstest
		(cd /tmp/pjdfstest && autoreconf -ifs > /dev/null 2>&1 && ./configure -q > /dev/null && make -s > /dev/null 2>&1) ||
			{ echo "pjdfstest build failed"; return 1; }
	fi
	sudo rm -rf /tmp/gcp
	sudo mkdir -p /tmp/gcp/ext4
	(cd /tmp/gcp/ext4 && sudo prove -r /tmp/pjdfstest/tests > "$out/pjd-ext4.log" 2>&1)
	tail -3 "$out/pjd-ext4.log"
	gcmount "$bin" root $c $m "" "-allow_other" "$out/gc-pjd.log" || return 1
	(cd $m && sudo prove -r /tmp/pjdfstest/tests > "$out/pjd-gc.log" 2>&1)
	tail -3 "$out/pjd-gc.log"
	gcumount root $m
	grep -E "^/tmp/pjdfstest/tests/\S+\.t " "$out/pjd-ext4.log" | grep -v " ok$" | awk '{print $1}' | sort -u > "$out/pjd-ext4-failed.txt"
	grep -E "^/tmp/pjdfstest/tests/\S+\.t " "$out/pjd-gc.log" | grep -v " ok$" | awk '{print $1}' | sort -u > "$out/pjd-gc-failed.txt"
	echo "failed only on gocryptfs:"
	comm -13 "$out/pjd-ext4-failed.txt" "$out/pjd-gc-failed.txt"
	check_log "$out/gc-pjd.log"
}

cmd=$1
shift
case $cmd in
diff) diff_cmd "$@" ;;
*) "$cmd" "$@" ;;
esac
