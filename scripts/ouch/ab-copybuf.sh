#!/usr/bin/env bash
# ouch a/b for ouch-org/ouch#338: copy between files and (de)compressors through a 128 KiB
# buffer instead of io::copy's 8 KiB one. Linux tarball (1.5 GB) as the big file, its tree
# (86k files) for archive extraction. Outputs of both sides are compared byte for byte.
# usage: ab-copybuf.sh <base ouch> <head ouch> <work dir> <rounds>
. "$(dirname "$0")/ab-lib.sh"

B=linux.tar
for f in zst lz4 gz sz; do [ -f big.$f ] || "$BASE_BIN" compress -y -q $B big.$f; done
[ -f tree.tar.zst ] || "$BASE_BIN" compress -y -q linux tree.tar.zst
[ -f tree.tar ] || "$BASE_BIN" compress -y -q linux tree.tar
[ -f tree.zip ] || "$BASE_BIN" compress -y -q linux tree.zip
[ -f fs.7z ] || "$BASE_BIN" compress -y -q linux/fs fs.7z
ls -l big.* tree.* fs.7z
echo "$(nproc) cpus"

PREP_D='rm -rf d-@SIDE@; mkdir d-@SIDE@; sync'
for f in zst lz4 gz sz; do
  case_add "decompress big.$f (1.5 GB out)" "$PREP_D; cat big.$f > /dev/null" "@BIN@ decompress -y -q big.$f -d d-@SIDE@"
done
for f in zst lz4; do
  case_add "compress 1.5 GB -> .$f" "rm -f c-@SIDE@.$f; sync; cat $B > /dev/null" "@BIN@ compress -y -q $B c-@SIDE@.$f"
done
for f in tree.tar.zst tree.tar tree.zip fs.7z; do
  case_add "extract $f" "$PREP_D; cat $f > /dev/null" "@BIN@ decompress -y -q $f -d d-@SIDE@"
done
run_cases
rm -rf d-base d-head c-base.* c-head.*
df -h . | tail -1

echo "## syscalls (one run each, strace -f -c)"
for side in base head; do
  bin=BASE_BIN; [ $side = head ] && bin=HEAD_BIN
  for f in big.zst tree.tar.zst; do
    rm -rf s; mkdir s
    strace -f -c -o /tmp/sc.txt "${!bin}" decompress -y -q $f -d s >/dev/null 2>&1
    echo "$side $f: $(awk '$NF=="read"||$NF=="write"||$NF=="total" {printf "%s=%s ", $NF, $4}' /tmp/sc.txt)"
  done
  rm -f s.zst
  strace -f -c -o /tmp/sc.txt "${!bin}" compress -y -q $B s.zst >/dev/null 2>&1
  echo "$side compress zst: $(awk '$NF=="read"||$NF=="write"||$NF=="total" {printf "%s=%s ", $NF, $4}' /tmp/sc.txt)"
done

echo "## output checks"
for f in zst lz4 gz sz; do
  for side in base head; do
    bin=BASE_BIN; [ $side = head ] && bin=HEAD_BIN
    rm -rf o-$side; mkdir o-$side; "${!bin}" decompress -y -q big.$f -d o-$side
  done
  cmp -s o-base/big $B && cmp -s o-head/big $B && echo "big.$f: base and head outputs identical to the input" || echo "big.$f: MISMATCH"
done
rm -rf o-base o-head
head -c $((24*1024*1024)) $B > m24
for f in zst lz4 gz sz xz lz bz2 bz3 br; do
  for side in base head; do
    bin=BASE_BIN; [ $side = head ] && bin=HEAD_BIN
    rm -f k-$side.$f; "${!bin}" compress -y -q -c 4 linux/fs/ext4/super.c k-$side.$f
    rm -f M-$side.$f; "${!bin}" compress -y -q -c 4 m24 M-$side.$f
    [ $f = zst ] || [ $f = lz4 ] && { rm -f K-$side.$f; "${!bin}" compress -y -q -c 4 $B K-$side.$f; }
  done
  cmp -s k-base.$f k-head.$f && r1=identical || r1=DIFFERENT
  cmp -s M-base.$f M-head.$f && r3=", 24 MiB file identical" || r3=", 24 MiB file DIFFERENT"
  r2=""; [ -f K-base.$f ] && { cmp -s K-base.$f K-head.$f && r2=", 1.5 GB file identical" || r2=", 1.5 GB file DIFFERENT"; }
  echo "compress .$f: $(stat -c %s linux/fs/ext4/super.c)-byte file $r1$r3$r2"
done
lz4 -dc K-head.lz4 | cmp -s - $B && echo "lz4 -dc of the head's 1.5 GB .lz4 gives the input back" || echo "lz4 -dc of the head's .lz4 DIFFERS"
rm -f K-* M-*
for f in tree.tar.zst tree.tar tree.zip fs.7z; do
  for side in base head; do
    bin=BASE_BIN; [ $side = head ] && bin=HEAD_BIN
    rm -rf x-$side; mkdir x-$side; "${!bin}" decompress -y -q $f -d x-$side
    (cd x-$side && find . -mindepth 1 -printf '%P %y %m %s %T@\n' | awk '$2=="l" {$NF="-"} {print}' | sort) > meta-$side.txt  # symlink mtimes are the extraction time on both sides
  done
  diff -r x-base x-head >/dev/null && r1="same bytes" || r1="DIFFERENT bytes"
  cmp -s meta-base.txt meta-head.txt && r2="same names, types, modes, sizes, mtimes (symlink mtimes left out)" || r2="DIFFERENT metadata ($(diff meta-base.txt meta-head.txt | head -3 | tr '\n' ' '))"
  echo "extract $f: $(wc -l < meta-head.txt) entries, $r1, $r2"
  if [ $f = tree.tar.zst ]; then
    diff -r linux x-head/linux >/dev/null && echo "  head output equals the source tree" || echo "  head output DIFFERS from the source tree"
  fi
  rm -rf x-base x-head
done
