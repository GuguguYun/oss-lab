#!/usr/bin/env bash
# Where does ouch spend time compared with the reference tools?
# usage: explore.sh <ouch binary> <work dir>
# Needs $W/linux.tar (a Linux release tarball) and $W/linux (the tree it holds).
set -u
OUCH=$1
W=$2
cd "$W"
OUT=$W/results.tsv
: > "$OUT"
NPROC=$(nproc)

# m <label> <cmd...>: wall seconds, user, sys, max RSS KiB
m() {
  local label=$1; shift
  sync; echo 3 | sudo tee /proc/sys/vm/drop_caches >/dev/null 2>&1 || true
  # warm the input like a second run would: we compare CPU work, not disk
  cat "$IN" > /dev/null 2>&1 || true
  local t0=$(date +%s.%N)
  /usr/bin/time -f "%e %U %S %M" -o /tmp/m.time "$@" > /dev/null 2> /tmp/m.err
  local rc=$?
  read -r e u s rss < /tmp/m.time
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$label" "$e" "$u" "$s" "$rss" "$rc" | tee -a "$OUT"
  [ $rc -eq 0 ] || tail -3 /tmp/m.err
}

# sc <label> <cmd...>: syscall counts of the busiest calls
sc() {
  local label=$1; shift
  strace -f -c -o /tmp/sc.txt "$@" > /dev/null 2>&1
  echo "### strace $label"
  awk 'NR>2 && $NF!="total" && $0 !~ /^-/ {print}' /tmp/sc.txt | sort -k4 -n -r | head -8
}

size() { stat -c %s "$1"; }

echo "## cpu: $(lscpu | grep 'Model name' | sed 's/.*: *//') x $NPROC"

BIG=$W/linux.tar
SUB=$W/sub.tar
head -c $((256*1024*1024)) "$BIG" > "$SUB"
echo "big=$(size $BIG) sub=$(size $SUB)"

echo "## single file, fast formats (input $(size $BIG) bytes)"
IN=$BIG
for f in gz zst lz4 sz; do
  rm -f big.$f
  m "ouch compress $f" "$OUCH" compress -y -q "$BIG" big.$f
  echo "size big.$f $(size big.$f)"
done
IN=big.gz;  m "pigz -c"        sh -c "pigz -c $BIG > ref.gz"
IN=big.zst; m "zstd -T0 -3"    sh -c "zstd -q -T0 -3 -c $BIG > ref.zst"
IN=big.lz4; m "lz4 -1"         sh -c "lz4 -q -1 -c $BIG > ref.lz4"
for f in gz zst lz4 sz; do
  IN=big.$f
  rm -rf d; mkdir d
  m "ouch decompress big.$f" "$OUCH" decompress -y -q big.$f -d d
  cmp -s d/big "$BIG" && echo "ok identical" || echo "MISMATCH $f"
done
IN=big.gz;  m "gzip -dc"   sh -c "gzip -dc big.gz > /dev/null"
IN=big.gz;  m "pigz -dc"   sh -c "pigz -dc big.gz > /dev/null"
IN=big.zst; m "zstd -dc"   sh -c "zstd -q -dc big.zst > /dev/null"
IN=big.lz4; m "lz4 -dc"    sh -c "lz4 -q -dc big.lz4 > /dev/null"
rm -rf d; mkdir d
sc "ouch decompress big.zst" "$OUCH" decompress -y -q big.zst -d d
rm -rf d; mkdir d
sc "ouch decompress big.lz4" "$OUCH" decompress -y -q big.lz4 -d d
rm -f x.zst
sc "ouch compress zst" "$OUCH" compress -y -q "$BIG" x.zst

echo "## single file, slow formats (input $(size $SUB) bytes)"
IN=$SUB
for f in xz lz bz2 bz3 lzma; do
  rm -f sub.$f
  m "ouch compress $f" "$OUCH" compress -y -q "$SUB" sub.$f
  echo "size sub.$f $(size sub.$f)"
done
m "xz -T0 -6"    sh -c "xz -T0 -6 -c $SUB > ref.xz";   echo "size ref.xz $(size ref.xz)"
m "xz -T1 -6"    sh -c "xz -T1 -6 -c $SUB > ref1.xz"
m "plzip -6"     sh -c "plzip -6 -c $SUB > ref.lz";    echo "size ref.lz $(size ref.lz)"
m "lzip -6"      sh -c "lzip -6 -c $SUB > ref1.lz"
m "lbzip2 -9"    sh -c "lbzip2 -9 -c $SUB > ref.bz2"
m "bzip2 -9"     sh -c "bzip2 -9 -c $SUB > ref1.bz2"
command -v bzip3 >/dev/null && m "bzip3 -j$NPROC" sh -c "bzip3 -j $NPROC -c $SUB > ref.bz3"
xz -lv sub.xz | grep -E 'Blocks|Streams' | head -3
xz -lv ref.xz | grep -E 'Blocks|Streams' | head -3
for f in sub.xz ref.xz ref1.xz sub.lz ref.lz ref1.lz sub.bz2 ref.bz2 sub.bz3 sub.lzma; do
  IN=$f
  rm -rf d; mkdir d
  m "ouch decompress $f" "$OUCH" decompress -y -q "$f" -d d
  cmp -s d/* "$SUB" && echo "ok identical" || echo "MISMATCH $f"
done
IN=ref.xz;  m "xz -dc -T0 ref.xz (multi-block)"  sh -c "xz -dc -T0 ref.xz > /dev/null"
IN=ref.xz;  m "xz -dc -T1 ref.xz"                sh -c "xz -dc -T1 ref.xz > /dev/null"
IN=sub.xz;  m "xz -dc -T0 ouch.xz"           sh -c "xz -dc -T0 sub.xz > /dev/null"
IN=ref.lz;  m "plzip -dc ref.lz"                 sh -c "plzip -dc ref.lz > /dev/null"
IN=ref.lz;  m "lzip -dc ref.lz"                  sh -c "lzip -dc ref.lz > /dev/null"
IN=ref.bz2; m "lbzip2 -dc"                       sh -c "lbzip2 -dc ref.bz2 > /dev/null"

echo "## tree (many small files)"
TREE=linux
SUBTREE=linux/fs
echo "tree files: $(find $TREE -type f | wc -l), bytes: $(du -sb $TREE | cut -f1)"
echo "subtree files: $(find $SUBTREE -type f | wc -l), bytes: $(du -sb $SUBTREE | cut -f1)"
IN=/dev/null
for f in tar tar.zst tar.gz zip; do
  rm -f tree.$f
  m "ouch compress tree -> $f" "$OUCH" compress -y -q "$TREE" tree.$f
  echo "size tree.$f $(size tree.$f)"
done
m "tar -cf tree" tar -cf ref-tree.tar "$TREE"
m "tar --zstd tree" sh -c "tar -cf - $TREE | zstd -q -T0 -3 > ref-tree.tar.zst"
m "zip -r tree" sh -c "zip -q -r ref-tree.zip $TREE"; echo "size ref-tree.zip $(size ref-tree.zip)"
for f in 7z tar.xz; do
  rm -f fs.$f
  m "ouch compress fs -> $f" "$OUCH" compress -y -q "$SUBTREE" fs.$f
  echo "size fs.$f $(size fs.$f)"
done
m "7z a fs (solid, mt)" 7z a -bd -mx5 ref-fs.7z "$SUBTREE"; echo "size ref-fs.7z $(size ref-fs.7z)"
m "7z a fs (non-solid)" 7z a -bd -mx5 -ms=off ref-fs-ns.7z "$SUBTREE"; echo "size ref-fs-ns.7z $(size ref-fs-ns.7z)"
m "7z a fs (solid, mt1)" 7z a -bd -mx5 -mmt=1 ref-fs-mt1.7z "$SUBTREE"
m "tar | xz -T0 fs" sh -c "tar -cf - $SUBTREE | xz -T0 -6 > ref-fs.tar.xz"; echo "size ref-fs.tar.xz $(size ref-fs.tar.xz)"
for f in tree.tar tree.tar.zst tree.tar.gz tree.zip fs.7z fs.tar.xz; do
  rm -rf x; mkdir x
  IN=$f
  m "ouch decompress $f" "$OUCH" decompress -y -q "$f" -d x
done
rm -rf x; mkdir x; m "tar -xf tree.tar" tar -xf tree.tar -C x
rm -rf x; mkdir x; m "tar --zstd -xf" sh -c "zstd -dc tree.tar.zst | tar -xf - -C x"
rm -rf x; mkdir x; m "unzip tree.zip" unzip -q tree.zip -d x
rm -rf x; mkdir x; m "7z x fs.7z" 7z x -bd -ox fs.7z
rm -rf x; mkdir x
sc "ouch decompress tree.tar.zst" "$OUCH" decompress -y -q tree.tar.zst -d x
rm -f t2.tar.zst
sc "ouch compress tree -> tar.zst" "$OUCH" compress -y -q "$TREE" t2.tar.zst
rm -rf x; mkdir x
sc "ouch decompress tree.zip" "$OUCH" decompress -y -q tree.zip -d x
for f in tree.tar.zst tree.zip fs.7z; do
  IN=$f
  m "ouch list $f" "$OUCH" list "$f"
done
