#!/usr/bin/env bash
# Does ouch keep the stored modification time when it extracts a 7z (and, for comparison, tar and zip)?
set -u
BASE_BIN=$1; HEAD_BIN=$2; W=$3
cd "$W"; rm -rf p; mkdir p; cd p
mkdir src
printf 'small\n' > src/small.txt
head -c 20000 /dev/urandom > src/twenty-k.bin
head -c 16384 /dev/urandom > src/sixteen-k.bin
touch -d '2001-02-03 04:05:06' src/*
7z a -bd -bb0 ref.7z ./src/* >/dev/null
tar -cf ref.tar src; zip -q -r ref.zip src
for side in base head; do
  bin=BASE_BIN; [ $side = head ] && bin=HEAD_BIN
  for a in ref.7z ref.tar ref.zip; do
    rm -rf out; mkdir out
    "${!bin}" decompress -y -q "$a" -d out >/dev/null 2>&1 || echo "$side $a failed"
    find out -type f -printf "$side $a %P %TY-%Tm-%Td %TH:%TM %s\n" | sort
  done
done
