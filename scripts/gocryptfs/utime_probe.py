#!/usr/bin/env python3
"""utime_probe.py <dir> [<backing dir>]: set (atime, mtime) pairs with
utimensat on a file and a directory under <dir>, print what lstat reports
right after, after the attribute cache timed out, and (if given) what the
backing file in <backing dir> (a -plaintextnames CIPHERDIR) has."""
import os
import sys
import time

d = sys.argv[1]
b = sys.argv[2] if len(sys.argv) > 2 else None
S = 1_000_000_000
pairs = [(0, 4102444800 * S), (1, 4102444800 * S), (1500000000 * S, 4102444800 * S),
         (4102444800 * S, 0), (0, 0), (-1 * S, 1500000000 * S), (1500000000 * S, 1600000000 * S),
         (0, 1500000000 * S)]
os.makedirs(os.path.join(d, "dir"), exist_ok=True)
with open(os.path.join(d, "file"), "w") as f:
    f.write("x")
for name in ("file", "dir"):
    p = os.path.join(d, name)
    for a, m in pairs:
        os.utime(p, ns=(a, m), follow_symlinks=False)
        st = os.lstat(p)
        line = "%-4s set a=%-20d m=%-20d -> a=%-20d m=%-20d" % (name, a, m, st.st_atime_ns, st.st_mtime_ns)
        time.sleep(1.2)  # FUSE attr timeout is 1 s
        st = os.lstat(p)
        line += " | after 1.2 s a=%-20d m=%-20d" % (st.st_atime_ns, st.st_mtime_ns)
        if b:
            st = os.lstat(os.path.join(b, name))
            line += " | backing a=%-20d m=%d" % (st.st_atime_ns, st.st_mtime_ns)
        bad = "" if (st.st_atime_ns, st.st_mtime_ns) == (a, m) else "  <-- differs"
        print(line + bad)
