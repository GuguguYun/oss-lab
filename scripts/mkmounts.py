#!/usr/bin/env python3
"""Create N bind mounts <base>/m1..mN of <base>/src with mount(2)."""
import ctypes
import os
import sys

MS_BIND = 4096

libc = ctypes.CDLL(None, use_errno=True)
base, count = sys.argv[1], int(sys.argv[2])
src = os.path.join(base, "src").encode()

for i in range(1, count + 1):
    target = os.path.join(base, f"m{i}")
    os.mkdir(target)
    if libc.mount(src, target.encode(), None, MS_BIND, None) != 0:
        err = ctypes.get_errno()
        sys.exit(f"mount {target}: {os.strerror(err)}")
