#!/usr/bin/env python3
# libfuse #1686, from the issue: rename("f", "f") on a high-level libfuse
# mount hangs forever while the lower file system flips the type of "f"
# between a regular file and a symlink.
# usage: libfuse-audit-hl-1686.py LOWER UPPER SECONDS
import os, sys, threading, time

lower, upper, budget = sys.argv[1], sys.argv[2], float(sys.argv[3])
lf, uf = os.path.join(lower, "f"), os.path.join(upper, "f")


def flip():
    tmp = lf + ".tmp"
    while True:
        if os.path.islink(lf):
            open(tmp, "w").close()
        else:
            os.symlink("target", tmp)
        os.rename(tmp, lf)
        time.sleep(0.05)


open(lf, "w").close()
threading.Thread(target=flip, daemon=True).start()

done = [0]
last = [time.time()]


def renamer():
    while True:
        try:
            os.rename(uf, uf)
        except OSError:
            pass
        done[0] += 1
        last[0] = time.time()


start = time.time()
threading.Thread(target=renamer, daemon=True).start()
while time.time() < start + budget:
    time.sleep(1)
    if time.time() - last[0] > 5:
        print(f"HANG after {last[0] - start:.1f} s and {done[0]} renames",
              flush=True)
        os._exit(1)
print(f"no hang in {done[0]} renames ({budget:.0f} s)", flush=True)
os._exit(0)
