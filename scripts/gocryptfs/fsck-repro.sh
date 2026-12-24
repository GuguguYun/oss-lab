#!/bin/bash
# fsck-repro.sh <ref bin> <base bin> <out> <fsstress args...>
# Runs as "tester": fills a fresh gocryptfs (made with <ref>) with fsstress,
# unmounts, then
#   - runs -fsck with <ref> and with <base> on the same CIPHERDIR,
#   - mounts it with each version and reads every file / lists the tree,
# so a corrupt filesystem and a wrong fsck can be told apart.
set -u
ref=$1 base=$2 out=$3
shift 3
PW=/tmp/gc-pw
FSSTRESS=/opt/xfstests/ltp/fsstress
c=/tmp/gcf/c m=/tmp/gcf/m
cd /tmp
mkdir -p "$out" $c $m
"$ref" -init -q -scryptn 10 -passfile $PW $c
"$ref" -q -passfile $PW $c $m
mkdir $m/st
$FSSTRESS -d $m/st "$@" > "$out/fsstress.log" 2>&1
echo "fsstress $*: rc=$?"
fusermount3 -u $m

for v in ref base; do
	bin=$ref
	[ $v = base ] && bin=$base
	"$bin" -fsck -passfile $PW $c > "$out/fsck-$v.log" 2>&1
	echo "fsck with $v: rc=$? $(grep -c 'error looking up' "$out/fsck-$v.log") lookup errors, $(tail -1 "$out/fsck-$v.log")"
	"$bin" -q -passfile $PW $c $m
	(cd $m && find . -printf '%y %n %i %s %p\n' | sort -k5 > "$out/tree-$v.txt")
	n=0 bad=0
	while IFS= read -r -d '' f; do
		n=$((n + 1))
		cat "$f" > /dev/null 2>> "$out/read-$v.log" || bad=$((bad + 1))
	done < <(find $m -type f -print0)
	echo "mounted with $v: $(wc -l < "$out/tree-$v.txt") entries, read $n files, $bad read errors"
	fusermount3 -u $m
done
diff <(awk '{print $1, $2, $4, $5}' "$out/tree-ref.txt") <(awk '{print $1, $2, $4, $5}' "$out/tree-base.txt") > /dev/null &&
	echo "tree listing through both versions: identical" || echo "tree listing differs between versions"

# debug output of the ref fsck around the first failed lookup
"$ref" -fsck -d -passfile $PW $c > "$out/fsck-ref-debug.log" 2>&1
first=$(grep -n -m1 'error looking up' "$out/fsck-ref-debug.log" | cut -d: -f1)
echo "first failed lookup at line $first of the debug log"
[ -n "$first" ] && sed -n "$((first > 60 ? first - 60 : 1)),$((first + 5))p" "$out/fsck-ref-debug.log" | cut -c1-300
# hard links and special files in the tree
echo "--- entries with more than one link, and non-regular non-directory entries"
awk '($1 == "f" && $2 > 1) || ($1 != "f" && $1 != "d")' "$out/tree-base.txt" | head -40
tar -C /tmp/gcf -czf "$out/cipherdir.tar.gz" c
