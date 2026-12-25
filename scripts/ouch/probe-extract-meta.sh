#!/usr/bin/env bash
# Extract the same archives with base and head and compare bytes and metadata entry by entry.
# Symlink mtimes are left out: neither build sets them, so they are the extraction time.
# Also counts write calls for an AES-encrypted stored (-mx0) 7z, whose decoder reads 512 bytes at a time.
set -u
BASE_BIN=$1; HEAD_BIN=$2; W=$3
cd "$W"; rm -rf em; mkdir em; cd em
"$BASE_BIN" compress -y -q ../linux tree.tar.zst
"$BASE_BIN" compress -y -q ../linux tree.zip
"$BASE_BIN" compress -y -q ../linux/fs fs.7z
"$BASE_BIN" compress -y -q --password secret ../linux/fs fs-aes.7z
head -c $((64*1024*1024)) ../linux.tar > big64.tar
7z a -bd -bso0 -psecret -mx0 stored-aes.7z big64.tar >/dev/null
touch -d '2001-02-03 04:05:06' big64.tar
7z a -bd -bso0 -mx0 stored.7z big64.tar >/dev/null
meta() { (cd "$1" && find . -mindepth 1 -printf '%P %y %m %s %T@\n' | awk '$2=="l" {$NF="-"} {print}' | sort); }
for a in tree.tar.zst tree.zip fs.7z "fs-aes.7z --password secret" "stored-aes.7z --password secret" stored.7z; do
  set -- $a; f=$1; shift
  for side in base head; do
    bin=BASE_BIN; [ $side = head ] && bin=HEAD_BIN
    rm -rf x-$side; mkdir x-$side; "${!bin}" decompress -y -q "$@" $f -d x-$side >/dev/null 2>&1 || echo "  $side failed on $f"
    meta x-$side > m-$side.txt
  done
  diff -r --no-dereference x-base x-head >/dev/null && b="same bytes" || b="DIFFERENT bytes"
  n=$(diff m-base.txt m-head.txt | grep -c '^<')
  echo "$f: $(wc -l < m-head.txt) entries, $b, $n entries with different name/type/mode/size/mtime (symlink mtimes left out)"
done
find x-head -name big64.tar -printf "stored.7z head mtime %TY-%Tm-%Td %TH:%TM\n"
for side in base head; do
  bin=BASE_BIN; [ $side = head ] && bin=HEAD_BIN
  rm -rf s; mkdir s
  strace -f -c -o /tmp/sc.txt "${!bin}" decompress -y -q --password secret stored-aes.7z -d s >/dev/null 2>&1
  echo "$side stored-aes.7z (64 MiB, AES, -mx0): $(awk '$NF=="write"||$NF=="read" {printf "%s=%s ", $NF, $4}' /tmp/sc.txt)"
done
