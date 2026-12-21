#!/usr/bin/env python3
"""Read stdin; print '<lines> <md5 prefix>' and keep the first 200 kB in argv[1]."""
import hashlib
import sys

h = hashlib.md5()
lines = 0
kept = 0
with open(sys.argv[1], "wb") as head:
    while True:
        b = sys.stdin.buffer.read(1 << 20)
        if not b:
            break
        h.update(b)
        lines += b.count(b"\n")
        if kept < 200000:
            head.write(b[:200000 - kept])
            kept += min(len(b), 200000 - kept)
print(lines, h.hexdigest()[:8])
