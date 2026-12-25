#!/usr/bin/env bash
# ouch a/b for lzip compression (ouch-org/ouch#892): base compresses .lz on one thread, head
# cuts the input into members like plzip and compresses them on all physical cores.
# usage: ab-lzip.sh <base ouch> <head ouch> <work dir> <rounds>
. "$(dirname "$0")/ab-lib.sh"

head -c $((128*1024*1024)) linux.tar > sub.tar
head -c $((64*1024*1024)) linux.tar > sub64.tar
mkdir -p tree && rm -rf tree/fs && cp -r linux/fs tree/fs
echo "inputs: sub.tar $(stat -c %s sub.tar) bytes; tree/fs $(find tree/fs -type f | wc -l) files $(du -sb tree/fs | cut -f1) bytes; $(nproc) cpus"

PREP_RM='rm -f out-@SIDE@.lz out-@SIDE@.tar.lz; cat sub.tar > /dev/null'
case_add "compress 128 MiB file -> .lz (level 6)" "$PREP_RM" '@BIN@ compress -y -q sub.tar out-@SIDE@.lz'
case_add "compress linux/fs tree -> .tar.lz"     "$PREP_RM" '@BIN@ compress -y -q tree/fs out-@SIDE@.tar.lz'
case_add "compress 64 MiB file -> .lz (level 9)" "$PREP_RM" '@BIN@ compress -y -q --level 9 sub64.tar out-@SIDE@.lz'
# decompression is not changed: control case
"$BASE_BIN" compress -y -q sub.tar ref-base.lz
case_add "decompress base .lz (control)" 'rm -rf dec-@SIDE@; mkdir dec-@SIDE@' '@BIN@ decompress -y -q ref-base.lz -d dec-@SIDE@' 
run_cases

echo "## output checks"
for side in base head; do
  bin=BASE_BIN; [ $side = head ] && bin=HEAD_BIN
  rm -f c-$side.lz; "${!bin}" compress -y -q sub.tar c-$side.lz
  rm -rf d-$side; mkdir d-$side; "${!bin}" decompress -y -q c-$side.lz -d d-$side
  cmp -s d-$side/c-$side sub.tar && r1=same || r1=DIFFERENT
  lzip -t c-$side.lz 2>/dev/null && r2=ok || r2=FAILED
  lzip -dc c-$side.lz | cmp -s - sub.tar && r3=same || r3=DIFFERENT
  members=$(python3 -c 'import sys,struct
d=open(sys.argv[1],"rb").read(); n=0; e=len(d)
while e>0: e-=struct.unpack("<Q",d[e-8:e])[0]; n+=1
print(n)' c-$side.lz)
  echo "$side: size $(stat -c %s c-$side.lz), members $members, ouch round trip $r1, lzip -t $r2, lzip -dc $r3"
done
for t in 1 2; do rm -f t$t.lz; "$HEAD_BIN" -c $t compress -y -q sub.tar t$t.lz; done
cmp -s t1.lz c-head.lz && cmp -s t2.lz c-head.lz && echo "head: same file with --threads 1, 2 and default" || echo "head: file DEPENDS on thread count"
# a file smaller than one member is byte-identical to the base output
head -c 1000000 sub.tar > small
for side in base head; do bin=BASE_BIN; [ $side = head ] && bin=HEAD_BIN; rm -f small-$side.lz; "${!bin}" compress -y -q small small-$side.lz; done
cmp -s small-base.lz small-head.lz && echo "1 MB input: base and head files are byte-identical" || echo "1 MB input: base and head files DIFFER"
plzip -6 -c sub.tar > ref-plzip.lz; echo "plzip -6 size $(stat -c %s ref-plzip.lz)"
for side in base head; do
  rm -rf td-$side; mkdir td-$side
  bin=BASE_BIN; [ $side = head ] && bin=HEAD_BIN
  "${!bin}" decompress -y -q out-$side.tar.lz -d td-$side
  diff -r tree/fs td-$side/fs >/dev/null 2>&1 || diff -r tree/fs td-$side/out-$side/fs >/dev/null && echo "$side tree round trip: same" || echo "$side tree round trip: DIFFERENT ($(ls td-$side))"
done
