#!/usr/bin/env python3
"""Make the first child of the root node of a kmod index point back at the root.

usage: index-backref.py <in.bin> <out.bin>
"""
import struct
import sys

PREFIX, VALUES, CHILDS, MASK = 0x80000000, 0x40000000, 0x20000000, 0x0FFFFFFF
data = bytearray(open(sys.argv[1], "rb").read())
magic, version, root = struct.unpack(">III", data[:12])
off = root & MASK
if root & PREFIX:
    off = data.index(b"\0", off) + 1
if not root & CHILDS:
    sys.exit("root has no children")
first, last = data[off], data[off + 1]
off += 2
for i in range(last - first + 1):
    (child,) = struct.unpack(">I", data[off + 4 * i:off + 4 * i + 4])
    if child & MASK:
        struct.pack_into(">I", data, off + 4 * i, root)
        print(f"root at {root & MASK:#x} flags {root >> 28:#x}: child '{chr(first + i)}' "
              f"{child:#010x} -> {root:#010x}")
        break
open(sys.argv[2], "wb").write(data)
