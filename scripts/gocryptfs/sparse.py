#!/usr/bin/env python3
"""sparse.py make <dir> | sums <dir>

make: files with holes in different places (start, middle, end, around 4 KiB
block boundaries, a data byte right after a hole). sums: sha256 of every
file, for comparing copies made by cp (SEEK_DATA/SEEK_HOLE), tar --sparse and
rsync --sparse with the originals."""
import hashlib
import os
import sys

LAYOUTS = {
    "hole-start": [(1 << 20, b"x" * 100)],
    "hole-mid": [(0, b"a" * 5000), (3 << 20, b"b" * 5000)],
    "hole-end": [(0, b"c" * 4096), ("trunc", 8 << 20)],
    "byte-after-hole": [(4096 * 9 + 1, b"d")],
    "unaligned": [(4095, b"e" * 2), (8191, b"f" * 2), (12289, b"g"), ("trunc", 70000)],
    "many": [(i * 65536 + (i % 7), b"h" * (1 + i % 100)) for i in range(64)],
    "edge-4k": [(4096, b"i" * 4096), (4096 * 3, b"j" * 4096)],
    "zeros-data": [(0, b"\0" * 8192), (8192, b"k")],
    "tail-1": [(10 << 20, b"z")],
}


def make(d):
    os.makedirs(d, exist_ok=True)
    for name, ops in LAYOUTS.items():
        with open(os.path.join(d, name), "wb") as f:
            for off, data in ops:
                if off == "trunc":
                    f.truncate(data)
                else:
                    f.seek(off)
                    f.write(data)


def sums(d):
    for name in sorted(os.listdir(d)):
        with open(os.path.join(d, name), "rb") as f:
            b = f.read()
        print("%s %d %s" % (name, len(b), hashlib.sha256(b).hexdigest()[:16]))


if __name__ == "__main__":
    {"make": make, "sums": sums}[sys.argv[1]](sys.argv[2])
