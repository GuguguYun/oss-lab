#!/usr/bin/env bash
# Which outputs (zip, 7z, tar and .lz4 chains) change between base and head? Prints the block size id from the outer lz4
# frame header (4 = 64 KiB, 5 = 256 KiB, 6 = 1 MiB, 7 = 4 MiB) and compares the bytes.
set -u
BASE_BIN=$1; HEAD_BIN=$2; W=$3
cd "$W"; rm -rf lz; mkdir lz; cd lz
head -c $((32*1024*1024)) ../linux.tar > big.tar
cp ../linux/fs/ext4/super.c small.c
cp -r ../linux/fs/ext4 tree
bd() { python3 -c 'import sys; d=open(sys.argv[1],"rb").read(6); print((d[5]>>4)&7 if d[:4]==b"\x04\x22\x4d\x18" else "not-lz4-frame")' "$1"; }
for spec in "tree out.zip" "big.tar out.zip" "tree out.7z" "tree out.tar" "tree out.tar.gz" "big.tar out.gz" "big.tar out.lz4" "small.c out.lz4" "tree out.tar.lz4" "big.tar out.zst.lz4" "big.tar out.gz.lz4" "tree out.tar.zst.lz4" "tree out.tar.gz.lz4" "tree out.zip.lz4" "tree out.7z.lz4" "big.tar out.lz4.zst"; do
  set -- $spec; in=$1; out=$2
  for side in base head; do
    bin=BASE_BIN; [ $side = head ] && bin=HEAD_BIN
    rm -f $side-$out; "${!bin}" compress -y -q "$in" "$side-$out" >/dev/null 2>&1 || echo "  $side failed on $out"
  done
  cmp -s base-$out head-$out && same=identical || same=DIFFERENT
  rm -rf rt; mkdir rt; "$HEAD_BIN" decompress -y -q head-$out -d rt >/dev/null 2>&1 && rt=ok || rt=FAILED
  echo "$in -> $out: base block id $(bd base-$out), head block id $(bd head-$out), $same, head decompresses: $rt"
done
