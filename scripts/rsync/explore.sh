#!/bin/bash
# rsync-explore.sh LABEL RSYNC OUTDIR [SCENARIO...]
# Runs a fixed set of local-transfer scenarios with one rsync binary (as root)
# and stores, per scenario: each command's rc/stdout/stderr, manifests of the
# resulting trees, and sanitizer logs. Two labels can then be diffed.
set -u
LABEL=$1 RS=$2 OUT=$3
shift 3
LAB=$(cd "$(dirname "$0")" && pwd)
LSH=${LSH:?LSH must point to support/lsh.sh}
W=/tmp/rx/$LABEL
rm -rf "$W"; mkdir -p "$W" "$OUT"
export LC_ALL=C.UTF-8 TZ=UTC
T=${RX_TIMEOUT:-300}

r() { # r TAG ARGS... : run rsync in $W, record rc/out/err
	local tag=$1; shift
	( cd "$W" && timeout "$T" "$RS" "$@" ) >"$OD/$tag.out" 2>"$OD/$tag.err" <"${RIN:-/dev/null}"
	echo $? >"$OD/$tag.rc"
}
rr() { # remote-shell variant through lsh (sender and receiver are separate rsync processes over a pipe)
	local tag=$1; shift
	r "$tag" -e "$LSH" --rsync-path="$RS" "$@"
}
m() { # m TAG DIR [manifest opts]
	local tag=$1 dir=$2; shift 2
	python3 "$LAB/manifest.py" "$W/$dir" "$@" >"$OD/$tag.man" 2>&1
}
gen() { python3 "$LAB/gen.py" "$@"; }
cpa() { cp -a "$W/$1" "$W/$2"; }

sc_basic() {
	gen tree "$W/src" 3000 1
	r 1 -a src/ dst/; m 1 dst
	r 2 -ai src/ dst/                       # no-op run: itemize must be empty
	gen mutate "$W/src" 2
	r 3 -ai src/ dst/; m 3 dst              # content-keep-mtime files are not seen
	r 4 -aic src/ dst/; m 4 dst             # -c must catch them
	r 5 -ai --delete src/ dst/; m 5 dst
}
sc_hlinks() {
	gen hlinks "$W/src" 400 3
	r 1 -aH src/ dst/; m 1 dst
	r 2 -aH --no-inc-recursive src/ dst2/; m 2 dst2
	# change link structure: unlink some, add links, rewrite one group
	( cd "$W/src" && rm -f h01/g0001_1 h02/g0002_0 && ln h03/g0003_0 h04/new_link3 2>/dev/null; ln h05/plain0005 h06/plain_link 2>/dev/null; true )
	find "$W/src" -name 'g001?_*' -print0 | head -z -n 3 | xargs -0 -r sh -c 'for f; do printf more >>"$f"; done' sh
	r 3 -aHi --delete src/ dst/; m 3 dst
	r 4 -aHi --delete --no-inc-recursive src/ dst2/; m 4 dst2
	rr 5 -aH src/ lh:"$W/dst3/"; m 5 dst3
}
sc_linkdest() {
	gen tree "$W/src" 1500 4
	r 1 -a src/ prev/
	gen mutate "$W/src" 5
	r 2 -ai --link-dest=../prev src/ new/; m 2 new
	python3 - "$W/prev" "$W/new" >"$OD/shared.txt" <<'EOF'
import os,sys
a,b=sys.argv[1:3]; shared=0; total=0
for dp,dn,fn in os.walk(b):
    for n in fn:
        p=os.path.join(dp,n); q=os.path.join(a,os.path.relpath(p,b))
        if os.path.isfile(p) and not os.path.islink(p):
            total+=1
            try:
                if os.stat(p).st_ino==os.stat(q).st_ino: shared+=1
            except OSError: pass
print('shared',shared,'of',total)
EOF
	r 3 -ai --link-dest=../prev --link-dest=../new src/ new2/; m 3 new2
	r 4 -ai --compare-dest=../prev src/ cmp/; m 4 cmp
	r 5 -ai --copy-dest=../prev src/ cpy/; m 5 cpy
	r 6 -aHi --link-dest="$W/prev" -X -A src/ new3/; m 6 new3
}
sc_delete() {
	gen tree "$W/src" 800 6
	r 0 -a src/ base/
	gen tree "$W/base/extra" 200 7
	mkdir -p "$W/base/keep" "$W/base/x.tmp"; echo k >"$W/base/keep/k"; echo t >"$W/base/a.tmp"
	for mode in before during delay after; do
		cpa base "d_$mode"
		r "$mode" -ai --delete-$mode --exclude='*.tmp' --filter='P keep/' src/ "d_$mode/"
		m "$mode" "d_$mode"
	done
	cpa base d_exc; r exc -ai --delete --delete-excluded --exclude='*.tmp' src/ d_exc/; m exc d_exc
	cpa base d_max; r max -ai --delete --max-delete=3 src/ d_max/; m max d_max
	cpa base d_bk; r bk -ai --delete -b --backup-dir="$W/bkdir" src/ d_bk/; m bk d_bk; m bkdir bkdir
	cpa base d_rr; rr rr -ai --delete src/ lh:"$W/d_rr/"; m rr d_rr
	cpa base d_force; mkdir -p "$W/src/f_dir_now"; echo x >"$W/d_force/f_dir_now"
	r force -ai --delete --force src/ d_force/; m force d_force
}
sc_backup() {
	gen tree "$W/src" 600 8
	r 0 -a src/ dst/
	gen mutate "$W/src" 9
	cpa dst dst2
	r 1 -ai -b --suffix=.bak src/ dst/; m 1 dst
	r 2 -ai -b --backup-dir=../bk --delete src/ dst2/; m 2 dst2; m 2bk bk
	gen mutate "$W/src" 10
	r 3 -ai -b --backup-dir=../bk --suffix=.v2 --delete src/ dst2/; m 3 dst2; m 3bk bk
}
sc_inplace() {
	mkdir -p "$W/src"; gen big "$W/src/big" 40 11
	for v in same shorter longer middle; do cp "$W/src/big" "$W/src/$v"; done
	r 0 -a src/ base/
	python3 - "$W/src" <<'EOF'
import os,sys
d=sys.argv[1]
os.truncate(d+'/shorter', 30<<20)
with open(d+'/longer','ab') as f: f.write(os.urandom(5<<20))
with open(d+'/middle','r+b') as f: f.seek(17<<20); f.write(b'M'*100000)
EOF
	for opt in inplace append append-verify partial-dir delay-updates whole-file; do
		cpa base "d_$opt"
		case $opt in
		partial-dir) args=(--partial-dir=.p) ;;
		*) args=("--$opt") ;;
		esac
		r "$opt" -aI --stats "${args[@]}" src/ "d_$opt/"; m "$opt" "d_$opt"
		cpa base "r_$opt"
		rr "r$opt" -aI --no-W --stats "${args[@]}" src/ lh:"$W/r_$opt/"; m "r$opt" "r_$opt"
	done
}
sc_sparse() {
	gen sparse "$W/src"
	r 1 -aS src/ d1/; m 1 d1 --blocks
	rr 2 -aS --no-W src/ lh:"$W/d2/"; m 2 d2 --blocks
	cpa d1 d3; gen sparse "$W/src"; truncate -s 40M "$W/src/hole-start"
	r 3 -aSI --inplace src/ d3/; m 3 d3 --blocks
	r 4 -a --preallocate src/ d4/; m 4 d4 --blocks
	r 5 -aS --preallocate src/ d5/; m 5 d5 --blocks
	cpa d1 d6; r 6 -aSI --append-verify src/ d6/; m 6 d6 --blocks
}
sc_compress() {
	gen tree "$W/src" 600 12
	for c in zlib zlibx lz4 zstd none; do
		rr "$c" -az --compress-choice=$c --stats src/ lh:"$W/d_$c/"; m "$c" "d_$c"
	done
	rr zstd19 -az --compress-choice=zstd --compress-level=19 src/ lh:"$W/d_z19/"; m zstd19 d_z19
	rr zlib9 -az --compress-choice=zlib --compress-level=9 --skip-compress=jpg/gz src/ lh:"$W/d_zl9/"; m zlib9 d_zl9
	rr zlib0 -az --compress-level=0 src/ lh:"$W/d_zl0/"; m zlib0 d_zl0
}
sc_checksum() {
	gen tree "$W/src" 600 13
	r 0 -a src/ base/
	gen mutate "$W/src" 14
	for c in md4 md5 xxh64 xxh128 xxh3 sha1 none; do
		cpa base "d_$c"
		rr "$c" -aci --checksum-choice=$c src/ lh:"$W/d_$c/"; m "$c" "d_$c"
	done
}
sc_filesfrom() {
	gen tree "$W/src" 500 15
	printf '%s\n' d000/ d001 ./d002/ f00010 nonexistent 'sp ace' empty/deeper/ d003/./d004 '' '#comment' ';comment' >"$W/list"
	tr '\n' '\0' <"$W/list" >"$W/list0"
	r 1 -a --files-from=list src/ d1/; m 1 d1
	r 2 -ar --files-from=list src/ d2/; m 2 d2
	r 3 -a --no-relative --files-from=list src/ d3/; m 3 d3
	r 4 -a --from0 --files-from=list0 src/ d4/; m 4 d4
	rr 5 -a --files-from=:"$W/list" lh:"$W/src/" d5/; m 5 d5
	rr 6 -a --files-from=list src/ lh:"$W/d6/"; m 6 d6
	RIN=$W/list r 7 -a --files-from=- src/ d7/; m 7 d7
}
sc_removesrc() {
	gen tree "$W/src" 500 16
	cpa src s2; cpa src s3
	r 1 -a --remove-source-files s2/ d1/; m 1 d1; m 1src s2
	rr 2 -a --remove-source-files lh:"$W/s3/" d2/; m 2 d2; m 2src s3
}
sc_itemize() {
	gen tree "$W/src" 300 17
	r 0 -aH src/ dst/
	( cd "$W/src" && chmod 600 d000/* 2>/dev/null; touch -d @1600000000 d001/* 2>/dev/null
	  chown 1234 d002/* 2>/dev/null; chgrp 4321 d003/* 2>/dev/null
	  rm -rf d004 && echo now-a-file >d004
	  rm -f d005/f* 2>/dev/null; mkdir -p d005/newdir && echo n >d005/newdir/n
	  for l in $(find . -maxdepth 2 -type l | head -3); do rm "$l"; ln -s changed-target "$l"; done
	  f=$(find . -type f -name 'f0*' | sort | head -1); ln "$f" hl-added; true )
	r n -aHi -n --delete src/ dst/
	r 1 -aHi --delete src/ dst/; m 1 dst
	r 2 -aHi --delete src/ dst/
	r of -aH --delete --out-format='%o|%i|%n|%L|%l|%b|%c|%f|%M|%B|%U|%G' src/ dst_of/
	r st -a --stats src/ dst_st/
	r ls --list-only -r src/
	r lsh -h --list-only -r src/
	r lshh -hh --list-only -r src/
	r p2 -a --info=progress2,stats2,name0 --no-inc-recursive src/ dst_p2/
}
sc_listbig() {
	mkdir -p "$W/src"
	truncate -s 3T "$W/src/three-tera" 2>/dev/null || truncate -s 200G "$W/src/three-tera"
	truncate -s 1000 "$W/src/k"; truncate -s 1023999 "$W/src/almost-mega"; truncate -s 0 "$W/src/zero"
	r ls --list-only src/
	r lsh -h --list-only src/
	r lshh -hh --list-only src/
	r lsn --list-only --no-h src/
	r mx -ain --max-size=1.5K src/ dst/
	r mn -ain --min-size=1M-1 src/ dst/
	r mx2 -ain --max-size=1000K+1 src/ dst/
	r bw -ain --bwlimit=1.5M src/ dst/
	r bs -ain --block-size=131072 src/ dst/
	r bs2 -ain --block-size=131073 src/ dst/
	r ma -ain --max-alloc=1G src/ dst/
}
sc_chmod() {
	gen tree "$W/src" 300 18
	r 1 -a --chmod=D2775,F664,u+x src/ d1/; m 1 d1
	r 2 -a --chmod=ugo=rwX src/ d2/; m 2 d2
	r 3 -a --chown=1234:5678 src/ d3/; m 3 d3
	r 4 -a --usermap=0:1000,*:65534 --groupmap='*:4444' src/ d4/; m 4 d4
	r 5 -a --numeric-ids --usermap=0-10:777 src/ d5/; m 5 d5
	r 6 -rlt --chmod=Fo-r,Dg+s -E src/ d6/; m 6 d6
	rr 7 -a --chown=nobody:nogroup src/ lh:"$W/d7/"; m 7 d7
}
sc_links() {
	gen tree "$W/src" 300 19
	mkdir -p "$W/outside"; echo out >"$W/outside/o"
	ln -s ../outside "$W/src/up-dir"; ln -s ../../outside/o "$W/src/d000/up-file" 2>/dev/null
	ln -s d000 "$W/src/dirlink"; ln -s self "$W/src/self"
	for o in a aL acopyunsafe asafe amunge; do
		case $o in
		a) args=(-a) ;; aL) args=(-aL) ;; acopyunsafe) args=(-a --copy-unsafe-links) ;;
		asafe) args=(-a --safe-links) ;; amunge) args=(-a --munge-links) ;;
		esac
		r "$o" "${args[@]}" src/ "d_$o/"; m "$o" "d_$o"
	done
	mkdir -p "$W/realdir"; ln -s "$W/realdir" "$W/dk"; mkdir -p "$W/dk_parent"; ln -s ../realdir "$W/dk_parent/d000"
	r K -aK src/ dk_parent/; m K dk_parent; m Kreal realdir
	r k -ak src/ d_k/; m k d_k
}
sc_names() {
	gen names "$W/src"
	r 1 -a src/ d1/; m 1 d1
	r 2 -ai src/ d1/
	r 3 --list-only -r src/
	r 4 -8 --list-only -r src/
	rr 5 -a src/ lh:"$W/d5/"; m 5 d5
	rr 6 -a --iconv=UTF-8,ISO-8859-1 src/ lh:"$W/d6/"; m 6 d6
	r 7 -a --relative "src/./$(cd "$W/src" && ls | grep '^aaa' | head -1)" d7/; m 7 d7
}
sc_special() {
	mkdir -p "$W/src/sub"
	mknod "$W/src/chr" c 1 3; mknod "$W/src/blk" b 7 200; mkfifo "$W/src/fifo"
	python3 -c "import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])" "$W/src/sub/sock"
	echo f >"$W/src/regular"
	r D -aD src/ d_D/; m D d_D
	r spec -a --specials src/ d_spec/; m spec d_spec
	r dev -a --devices src/ d_dev/; m dev d_dev
	r none -a --no-D src/ d_none/; m none d_none
	rr rD -aD src/ lh:"$W/d_rD/"; m rD d_rD
	r again -aDi src/ d_D/
}
sc_onefs() {
	gen tree "$W/src" 200 20
	mkdir -p "$W/src/mnt"; mount -t tmpfs tmpfs "$W/src/mnt"; echo inner >"$W/src/mnt/inner"; mkdir "$W/src/mnt/sub"
	r x -ax src/ d_x/; m x d_x
	r xx -axx src/ d_xx/; m xx d_xx
	r all -a src/ d_all/; m all d_all
	umount "$W/src/mnt"
}
sc_update() {
	gen tree "$W/src" 400 21
	r 0 -a src/ base/
	gen mutate "$W/src" 22
	( cd "$W/base" && find . -type f -name 'f00*' | head -20 | xargs -r touch -d @1900000000 )
	for o in u existing ignore-existing size-only mw2 I; do
		case $o in
		u) args=(-au) ;; existing) args=(-a --existing) ;; ignore-existing) args=(-a --ignore-existing) ;;
		size-only) args=(-a --size-only) ;; mw2) args=(-a --modify-window=2) ;; I) args=(-aI) ;;
		esac
		cpa base "d_$o"; echo new >"$W/src/brand-new-$o"
		r "$o" -i "${args[@]}" src/ "d_$o/"; m "$o" "d_$o"
	done
	r U -aU src/ d_U/; m U d_U --atime
	r Uin -aU --open-noatime src/ d_Uin/; m Uin d_Uin --atime; m Usrc src --atime
}
sc_batch() {
	gen tree "$W/src" 400 23
	r 0 -a src/ old/
	gen mutate "$W/src" 24
	cpa old d1; cpa old d2; cpa old d3
	r w -a --write-batch=b1 src/ d1/; m w d1
	r rb -a --read-batch=b1 d2/; m rb d2
	r ow -a --only-write-batch=b2 src/ d3/; m ow d3
	cpa old d4; r rb2 -a --read-batch=b2 d4/; m rb2 d4
	rr rw -a --write-batch=b3 src/ lh:"$W/d5/"
}
sc_daemon() {
	gen tree "$W/src" 300 25
	mkdir -p "$W/mod" "$W/ro"; cp -a "$W/src/." "$W/ro/"; echo s >"$W/ro/x.secret"
	cat >"$W/rsyncd.conf" <<EOF
pid file = $W/rsyncd.pid
port = 18730
log file = $W/rsyncd.log
[m]
	path = $W/mod
	read only = no
	uid = root
	gid = root
	use chroot = yes
[ro]
	path = $W/ro
	read only = yes
	exclude = *.secret
	refuse options = delete
[nc]
	path = $W/mod
	use chroot = no
	read only = no
	uid = nobody
	gid = nogroup
EOF
	( timeout 600 "$RS" --daemon --no-detach --config="$W/rsyncd.conf" >"$OD/daemon.out" 2>"$OD/daemon.err" & )
	for i in $(seq 50); do "$RS" rsync://localhost:18730/ >/dev/null 2>&1 && break; sleep 0.2; done
	r list rsync://localhost:18730/
	r listro rsync://localhost:18730/ro/
	r pull -a rsync://localhost:18730/ro/ d_pull/; m pull d_pull
	r push -a src/ rsync://localhost:18730/m/; m push mod
	r pushdel -a --delete src/d000/ rsync://localhost:18730/m/; m pushdel mod
	r refused -a --delete rsync://localhost:18730/ro/ d_ref/
	printf '%s\n' d001/ f00010 x.secret >"$W/list"
	r ff -a --files-from=list rsync://localhost:18730/ro/ d_ff/; m ff d_ff
	r nc -a src/ rsync://localhost:18730/nc/; m nc mod
	kill "$(cat "$W/rsyncd.pid" 2>/dev/null)" 2>/dev/null; sleep 0.5
	cp "$W/rsyncd.log" "$OD/rsyncd.log" 2>/dev/null
}
sc_bigdelta() {
	mkdir -p "$W/src" "$W/dst"
	gen big "$W/src/f" 200 26
	cp "$W/src/f" "$W/dst/f"
	python3 - "$W/src/f" <<'EOF'
import os,sys
p=sys.argv[1]; d=bytearray(open(p,'rb').read())
for i in range(10): d[i*(len(d)//10)+12345]^=0x55
d[100<<20:100<<20]=os.urandom(777)   # insertion shifts the tail
del d[-12345:]
open(p,'wb').write(d)
EOF
	cpa dst dst2; cpa dst dst3
	rr 1 -a --no-W --stats src/ lh:"$W/dst/"; m 1 dst
	rr 2 -a --no-W --inplace --stats src/ lh:"$W/dst2/"; m 2 dst2
	rr 3 -a --no-W --block-size=1048576 --stats src/ lh:"$W/dst3/"; m 3 dst3
}
sc_mkpath() {
	gen tree "$W/src" 100 27
	r 1 -a --mkpath src/ d/a/b/c/; m 1 d
	r 2 -a --mkpath src/f00011 d2/x/y/; m 2 d2
	r 3 -a --mkpath src/f00011 d3/x/y; m 3 d3
	r 4 -a src/f00011 d4/x/y/
	rr 5 -a --mkpath src/ lh:"$W/d5/a/b/"; m 5 d5
}
sc_aclx() {
	gen tree "$W/src" 200 28
	( cd "$W/src" && for f in $(find . -type f | head -40); do setfacl -m u:1234:rw,g:4321:r "$f"; setfattr -n user.k -v "$(head -c 300 /dev/urandom | base64 -w0)" "$f"; done
	  for d in $(find . -mindepth 1 -type d | head -10); do setfacl -d -m u:1234:rwx "$d"; done
	  setfattr -n user.big -v "0s$(head -c 3000 /dev/urandom | base64 -w0)" d000 2>/dev/null; true )
	r 1 -aAX src/ d1/; m 1 d1
	r 2 -aAXi src/ d1/
	( cd "$W/src" && for f in $(find . -type f | head -10); do setfacl -x u:1234 "$f"; setfattr -x user.k "$f"; done )
	r 3 -aAXi src/ d1/; m 3 d1
	rr 4 -aAX src/ lh:"$W/d4/"; m 4 d4
	rr 5 -aAX -M--fake-super src/ lh:"$W/d5/"; m 5 d5
	rr 6 -aAX --fake-super lh:"$W/d5/" d6/; m 6 d6
}
sc_new() { # options added after 3.4; reference builds reject them
	gen tree "$W/src" 500 29
	touch "$W/src/d000/.nobackup"
	r 0 -a src/ base/
	gen mutate "$W/src" 30
	r skip -a --skip-dir-with=.nobackup src/ d_skip/; m skip d_skip
	cpa base d_ul; ( cd "$W/d_ul" && for l in $(find . -type l | head -5); do touch -h -d @2000000000 "$l"; done )
	r ul -ai --update-links src/ d_ul/; m ul d_ul
	r cd -a --fake-super --chmod-dest=D755,F644 src/ d_cd/; m cd d_cd
	r ftb -ai --file-transfer-budget=1M src/ d_ftb/; m ftb d_ftb
	cpa base d_cdd; r cdd -ai --compare-dest-per-dir=.. src/ d_cdd/; m cdd d_cdd
	r ft -ai --fuzzy-tree src/ base/; m ft base
	r pl -a --placement-log="$W/place.log" src/ d_pl/; m pl d_pl; cp "$W/place.log" "$OD/place.log" 2>/dev/null
	r to -ai --time-only src/ d_to/; m to d_to
	r ds -ai --delay-symlinks src/ d_ds/; m ds d_ds
	r nice -a --nice=5 src/ d_nice/
	r sa -a --stop-after=1 src/ d_sa/
}

SCEN=${*:-basic hlinks linkdest delete backup inplace sparse compress checksum filesfrom removesrc itemize listbig chmod links names special onefs update batch daemon bigdelta mkpath aclx new}
for sc in $SCEN; do
	OD=$OUT/$sc; mkdir -p "$OD"
	rm -rf "${W:?}"/*
	export ASAN_OPTIONS="log_path=$OD/asan:detect_leaks=0:abort_on_error=0:halt_on_error=0"
	export UBSAN_OPTIONS="log_path=$OD/ubsan:print_stacktrace=1:halt_on_error=0"
	start=$(date +%s.%N)
	"sc_$sc" >"$OD/script.log" 2>&1
	end=$(date +%s.%N)
	unset ASAN_OPTIONS UBSAN_OPTIONS
	echo "$sc $(echo "$end - $start" | bc)" >>"$OUT/times.txt"
done
rm -rf "$W"
