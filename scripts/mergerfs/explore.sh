#!/bin/bash
# mergerfs exploration on a GitHub runner (see .github/workflows/mergerfs-explore.yml)
#
#   explore.sh deps                                packages, user "tester", fsx/fsstress
#   explore.sh build <repo> <ref> <name> [make var=val...]   -> /opt/mfs/<name> (+ src in /tmp/mfsbuild/<name>/src)
#   explore.sh suite <name> <outdir>               upstream unit tests + tests/run-tests (as root)
#   explore.sh diff <bin> <mode> <seeds> <steps> <outdir> [config...]
#       mode: root (mergerfs and the test as root), rootother (mergerfs as root
#             with allow_other, test as "tester"), user (both as "tester")
#   explore.sh scen <bin> <outdir>                 real-world workloads on a 3-branch pool
#   explore.sh enospc <bin> <outdir>               moveonenospc scenarios
set -u
here=/opt/mfsscripts
FSX=/opt/xfstests/ltp/fsx
FSSTRESS=/opt/xfstests/ltp/fsstress
IMGS=/var/tmp/mfsimg

# label|number of branches|mount options (added to the common ones)
CONFIGS=(
	"b1|1|"
	"b2pfrd|2|"
	"b2ff|2|category.create=ff"
	"b3mfs|3|category.create=mfs"
	"b2epmfs|2|category.create=epmfs"
	"b2full|2|cache.files=full"
	"b2autofull|2|cache.files=auto-full"
	"b2wb|2|cache.files=full,cache.writeback=true"
	"b2pt|2|cache.files=full,passthrough.io=rw"
	"b2cor|2|func.readdir=cor:2"
	"b2proc|2|read-thread-count=2,process-thread-count=4"
	"b2nocache|2|cache.attr=0,cache.entry=0,cache.negative-entry=0"
)
COMMON="minfreespace=16M"

deps() {
	sudo apt-get update -qq
	sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
		fuse3 git rsync sqlite3 attr acl python3 \
		autoconf automake libtool libtool-bin make gcc g++ libacl1-dev libaio-dev \
		uuid-dev xfslibs-dev libgdbm-dev liburing-dev perl e2fsprogs > /tmp/apt.log 2>&1 ||
		{ tail -40 /tmp/apt.log; exit 1; }
	echo 'user_allow_other' | sudo tee -a /etc/fuse.conf > /dev/null
	id tester > /dev/null 2>&1 || sudo useradd -m tester
	sudo mkdir -p $here
	sudo cp "$(dirname "$(readlink -f "$0")")"/* $here/
	sudo chmod -R a+rX $here
	sudo mkdir -p /opt/xfstests
	sudo chown "$(id -u)" /opt/xfstests
	git clone -q --depth 1 https://git.kernel.org/pub/scm/fs/xfs/xfstests-dev.git /opt/xfstests
	make -C /opt/xfstests -j"$(nproc)" > /tmp/xfstests-make.log 2>&1 || { tail -40 /tmp/xfstests-make.log; exit 1; }
	ls -l $FSX $FSSTRESS
	sudo chmod -R a+rX /opt/xfstests
}

build() {
	local repo=$1 ref=$2 name=$3 dir=/tmp/mfsbuild/$3
	shift 3
	mkdir -p "$dir"
	git clone -q "https://github.com/$repo.git" "$dir/src"
	git -C "$dir/src" checkout -q "$ref"
	git -C "$dir/src" log -1 --format="$name: %H %s"
	if [ ! -e /tmp/build-env ]; then
		sudo "$dir/src/buildtools/install-build-pkgs" > /tmp/build-pkgs.log 2>&1 || { tail -30 /tmp/build-pkgs.log; exit 1; }
	fi
	if [ ! -s /tmp/build-env ]; then
		# older trees' install-build-pkgs do not write it: newest installed g++
		local gxx
		gxx=$(ls /usr/bin/g++-[0-9]* 2> /dev/null | sort -V | tail -1)
		gxx=${gxx:-/usr/bin/g++}
		printf 'export CC=%s\nexport CXX=%s\n' "${gxx/g++/gcc}" "$gxx" > /tmp/build-env
	fi
	# shellcheck disable=SC1091
	. /tmp/build-env
	echo "$*" > "$dir/make-args"
	(cd "$dir/src" && make -j"$(nproc)" "$@" > "$dir/build.log" 2>&1) || { tail -40 "$dir/build.log"; exit 1; }
	sudo mkdir -p /opt/mfs
	sudo install -m 755 "$dir/src/build/mergerfs" "/opt/mfs/$name"
	"/opt/mfs/$name" --version 2>&1 | head -1
	echo "built with: $CXX $("$CXX" -dumpversion) $*"
}

suite() {
	local name=$1 out dir=/tmp/mfsbuild/$1/src rc margs
	mkdir -p "$2"
	out=$(realpath "$2")
	# shellcheck disable=SC1091
	. /tmp/build-env
	margs=$(cat "$dir/../make-args")
	# shellcheck disable=SC2086
	(cd "$dir" && make -j"$(nproc)" tests $margs > "$out/unit-build.log" 2>&1) || { tail -30 "$out/unit-build.log"; }
	if [ -x "$dir/build/tests" ]; then
		(cd "$dir" && timeout 600 ./build/tests > "$out/unit.log" 2>&1)
		echo "unit tests rc=$? $(tail -1 "$out/unit.log")"
	else
		echo "unit tests: not built"
	fi
	if [ -e "$dir/tests/run-tests" ]; then
		(cd "$dir" && sudo timeout 1500 python3 tests/run-tests > "$out/integration.log" 2>&1)
		rc=$?
		echo "integration (root) rc=$rc: $(grep -c ': PASS' "$out/integration.log") pass, $(grep -c ': FAIL' "$out/integration.log") fail, $(grep -c ': SKIP' "$out/integration.log") skip"
		grep -E ': (FAIL|SKIP)' "$out/integration.log" | cut -c1-300 | head -30
	fi
}

as() {
	local who=$1
	shift
	case $who in
	root) sudo "$@" ;;
	*) sudo -u "$who" "$@" ;;
	esac
}

mounted() {
	grep -q " $1 fuse" /proc/self/mounts
}

# images <n>: fresh ext4 loop images ref, b1..bn mounted under $IMGS
images() {
	local n=$1 d
	sudo mkdir -p $IMGS
	for d in ref b1 b2 b3; do
		if grep -q " $IMGS/$d " /proc/self/mounts; then sudo umount "$IMGS/$d"; fi
		sudo rm -f "$IMGS/$d.img"
	done
	for d in ref $(seq -f 'b%g' 1 "$n"); do
		sudo truncate -s 1G "$IMGS/$d.img"
		sudo mkfs.ext4 -q -F "$IMGS/$d.img"
		sudo mkdir -p "$IMGS/$d"
		sudo mount -o loop "$IMGS/$d.img" "$IMGS/$d"
	done
}

# mfsmount <bin> <who> <branches> <mnt> <opts> <log>
mfsmount() {
	local bin=$1 who=$2 br=$3 m=$4 o=$5 log=$6 i
	as "$who" mkdir -p "$m"
	as "$who" env ASAN_OPTIONS=detect_leaks=1:log_path=$log.asan UBSAN_OPTIONS=print_stacktrace=1:log_path=$log.ubsan \
		"$bin" -f -o "$o" "$br" "$m" >> "$log" 2>&1 &
	for i in $(seq 100); do
		mounted "$m" && return 0
		sleep 0.1
	done
	echo "mount of $m did not come up"
	cat "$log"
	return 1
}

mfsumount() {
	local who=$1 m=$2 i
	if [ "$who" = root ]; then
		sudo umount "$m" 2> /dev/null || sudo umount -l "$m"
	else
		as "$who" fusermount3 -u "$m" 2> /dev/null || as "$who" fusermount3 -u -z "$m"
	fi
	for i in $(seq 100); do
		mounted "$m" || break
		sleep 0.1
	done
	# let the daemon exit (sanitizer reports are written at exit)
	for i in $(seq 50); do
		pgrep -f "mfsd/m-" > /dev/null || break
		sleep 0.1
	done
}

diff_cmd() {
	local bin=$1 mode=$2 seeds=$3 steps=$4 out=$5
	shift 5
	local want=("$@") cfg label nb mo who testwho rootflag seed base br k n=0
	mkdir -p "$out"
	sudo mkdir -p /tmp/mfsd
	sudo chmod 1777 /tmp/mfsd
	case $mode in
	user) who=tester testwho=tester rootflag="" ;;
	root) who=root testwho=root rootflag="--root" ;;
	rootother) who=root testwho=tester rootflag="" ;;
	esac
	images 3
	for cfg in "${CONFIGS[@]}"; do
		IFS='|' read -r label nb mo <<< "$cfg"
		if [ ${#want[@]} -gt 0 ] && ! printf '%s\n' "${want[@]}" | grep -qx "$label"; then
			continue
		fi
		mo="$COMMON${mo:+,$mo}"
		[ $mode = rootother ] && mo="$mo,allow_other"
		for seed in $(seq 1 "$seeds"); do
			base=mfsd/m-$mode-$label-$seed
			br=""
			for k in $(seq 1 "$nb"); do
				sudo mkdir -p "$IMGS/b$k/$mode-$label-$seed"
				[ $who != root ] && sudo chown "$who" "$IMGS/b$k/$mode-$label-$seed"
				br="$br${br:+:}$IMGS/b$k/$mode-$label-$seed"
			done
			sudo mkdir -p "$IMGS/ref/$mode-$label-$seed" "/tmp/$base"
			sudo chmod 755 "/tmp/$base"
			[ $who != root ] && sudo chown "$who" "/tmp/$base"
			case $mode in
			user) sudo chown tester "$IMGS/ref/$mode-$label-$seed" ;;
			rootother) sudo chmod 777 "$IMGS/ref/$mode-$label-$seed" ;;
			esac
			mfsmount "$bin" "$who" "$br" "/tmp/$base" "$mo" "/tmp/mfsd/mfs-$mode-$label.log" || continue
			[ $mode = rootother ] && sudo chmod 777 "/tmp/$base"
			as "$testwho" timeout 900 python3 "$here/diff.py" run "$IMGS/ref/$mode-$label-$seed" "/tmp/$base" "$seed" "$steps" \
				"$mode/$label" "/tmp/mfsd/$mode.jsonl" $rootflag --branches "$br"
			mfsumount "$who" "/tmp/$base"
			sudo rm -rf "$IMGS/ref/$mode-$label-$seed" "/tmp/$base"
			for k in $(seq 1 "$nb"); do sudo rm -rf "$IMGS/b$k/$mode-$label-$seed"; done
			n=$((n + 1))
		done
	done
	sudo sh -c "cp /tmp/mfsd/$mode.jsonl /tmp/mfsd/mfs-$mode-*.log* '$out/'" 2> /dev/null
	sudo chown -R "$(id -u)" "$out"
	echo "$n sequences"
}

check_log() {
	grep -H -n -i -E "ERROR: AddressSanitizer|runtime error|LeakSanitizer|abort|segfault|assert|terminate" "$@" 2> /dev/null | head -40
}

# real-world workloads on a 3-branch pool, mergerfs as root with allow_other,
# workloads as "tester"
scen() {
	local bin=$1 out=$2 m=/tmp/mfss/m opts
	mkdir -p "$out"
	out=$(realpath "$out")
	images 3
	sudo mkdir -p /tmp/mfss
	sudo chmod 777 /tmp/mfss
	for k in 1 2 3; do sudo mkdir -p "$IMGS/b$k/s"; done
	opts="$COMMON,allow_other,category.create=pfrd,cache.files=auto-full"
	mfsmount "$bin" root "$IMGS/b1/s:$IMGS/b2/s:$IMGS/b3/s" $m "$opts" "$out/mfs-scen.log" || return 1
	sudo chmod 777 $m
	tar -C / -cf /tmp/mfss/src.tar usr/include usr/share/doc 2> /dev/null
	chmod 644 /tmp/mfss/src.tar
	sudo -u tester bash $here/explore.sh scen_user $m /tmp/mfss/out
	sudo cp -r /tmp/mfss/out/. "$out/" 2> /dev/null
	echo "### files per branch"
	for k in 1 2 3; do echo "b$k: $(sudo find "$IMGS/b$k/s" -type f | wc -l) files, $(sudo du -sm "$IMGS/b$k/s" | cut -f1) MiB"; done
	mfsumount root $m
	check_log "$out"/mfs-scen.log*
	sudo chown -R "$(id -u)" "$out"
}

# runs as "tester"
scen_user() {
	local m=$1 out=$2 rc args
	cd /tmp || return 1
	mkdir -p "$out"

	echo "### fsx (mmap and plain I/O)"
	for args in "-N 30000" "-N 30000 -W -R" "-N 20000 -l 4194304 -o 262144" "-N 20000 -W -R -l 1048576 -o 65536"; do
		# shellcheck disable=SC2086
		$FSX $args -S 7 $m/fsx.$RANDOM > "$out/fsx.log" 2>&1
		rc=$?
		echo "fsx $args: rc=$rc $(tail -1 "$out/fsx.log")"
		[ $rc -ne 0 ] && tail -30 "$out/fsx.log"
	done

	echo "### fsstress (8 procs)"
	mkdir -p $m/st
	timeout 600 $FSSTRESS -d $m/st -n 3000 -p 8 -s 11 > "$out/fsstress.log" 2>&1
	echo "fsstress rc=$? $(tail -2 "$out/fsstress.log" | tr '\n' ' ')"

	echo "### git"
	git clone -q https://github.com/trapexit/mergerfs.git $m/repo > "$out/git.log" 2>&1
	echo "git clone rc=$?"
	(cd $m/repo && git fsck --full > "$out/git-fsck.log" 2>&1; echo "git fsck rc=$?")
	(cd $m/repo && git gc -q > "$out/git-gc.log" 2>&1; echo "git gc rc=$?"; git fsck --full > /dev/null 2>&1; echo "git fsck after gc rc=$?")
	(cd $m/repo && git checkout -q 2.42.0 && git checkout -q - && git status --porcelain | wc -l | sed 's/^/git status changed files: /')

	echo "### tar round trip"
	mkdir -p $m/tar /tmp/mfss/x
	tar -C $m/tar -xf /tmp/mfss/src.tar; echo "tar x rc=$?"
	tar -C /tmp/mfss/x -xf /tmp/mfss/src.tar
	diff -r --no-dereference /tmp/mfss/x $m/tar > "$out/tar-diff.log" 2>&1; echo "diff vs ext4 extract rc=$? ($(wc -l < "$out/tar-diff.log") lines)"
	tar -C $m/tar -cf /tmp/mfss/back.tar usr; echo "tar c rc=$?"
	mkdir -p /tmp/mfss/y && tar -C /tmp/mfss/y -xf /tmp/mfss/back.tar
	diff -r --no-dereference /tmp/mfss/x /tmp/mfss/y > /dev/null 2>&1; echo "tar back diff rc=$?"

	echo "### rsync"
	rsync -aHAX /tmp/mfss/x/ $m/rs/ > "$out/rsync.log" 2>&1; echo "rsync in rc=$?"
	rsync -aHAXc --dry-run --itemize-changes /tmp/mfss/x/ $m/rs/ | grep -v '^\.d' | wc -l | sed 's/^/rsync -c re-check differences: /'
	mv $m/rs/usr/include $m/rs/inc-moved && mv $m/rs/inc-moved $m/rs/usr/include; echo "mv dir there and back rc=$?"
	rsync -aHAXc --dry-run --itemize-changes /tmp/mfss/x/ $m/rs/ | grep -v '^\.d' | wc -l | sed 's/^/rsync -c after mv differences: /'

	echo "### sqlite"
	for jm in wal delete; do
		rm -f $m/db-$jm.sqlite*
		python3 - "$m/db-$jm.sqlite" "$jm" > "$out/sqlite-$jm.log" 2>&1 <<-'EOF'
			import hashlib, sqlite3, sys
			db = sqlite3.connect(sys.argv[1])
			db.execute("pragma journal_mode=%s" % sys.argv[2])
			db.execute("create table t(id integer primary key, v blob)")
			for i in range(20000):
			    db.execute("insert into t(v) values(?)", (hashlib.sha256(str(i).encode()).digest() * (i % 20 + 1),))
			    if i % 500 == 0:
			        db.commit()
			db.commit()
			db.execute("delete from t where id % 3 = 0"); db.commit()
			db.execute("vacuum")
			h = hashlib.sha256()
			for (v,) in db.execute("select v from t order by id"):
			    h.update(v)
			print(db.execute("pragma integrity_check").fetchone()[0], db.execute("select count(*) from t").fetchone()[0], h.hexdigest()[:16])
		EOF
		echo "sqlite $jm: $(tail -1 "$out/sqlite-$jm.log")"
	done
	echo "### hard links and renames across directories"
	mkdir -p $m/hl/a $m/hl/b
	for i in $(seq 200); do echo "$i" > $m/hl/a/f$i; ln $m/hl/a/f$i $m/hl/b/g$i 2>> "$out/hl.log"; done
	echo "ln errors: $(wc -l < "$out/hl.log")"
	for i in $(seq 200); do mv $m/hl/a/f$i $m/hl/b/h$i 2>> "$out/mv.log"; done
	echo "mv errors: $(wc -l < "$out/mv.log"); nlink!=2: $(find $m/hl/b -name 'g*' -links -2 | wc -l)"
}

enospc() {
	local bin=$1 out=$2 v
	mkdir -p "$out"
	out=$(realpath "$out")
	for v in "off|cache.files=off" "full|cache.files=full" "wb|cache.files=full,cache.writeback=true" "autofull|cache.files=auto-full"; do
		sudo timeout 900 python3 $here/enospc.py "$bin" "${v%%|*}" "minfreespace=0,category.create=ff,${v#*|}" "$out/enospc.jsonl"
		sudo timeout 900 python3 $here/enospc.py "$bin" "${v%%|*}-user" "minfreespace=0,category.create=ff,${v#*|}" "$out/enospc.jsonl" --as-user tester
	done
	sudo chown -R "$(id -u)" "$out"
	check_log "$out"/*.log*
}

cmd=$1
shift
case $cmd in
deps) deps ;;
build) build "$@" ;;
suite) suite "$@" ;;
diff) diff_cmd "$@" ;;
scen) scen "$@" ;;
scen_user) scen_user "$@" ;;
enospc) enospc "$@" ;;
*) echo "unknown command $cmd"; exit 2 ;;
esac
