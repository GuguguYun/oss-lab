#!/usr/bin/env python3
"""Generate input data for dracut-sh-scale.sh.

  tree DIR N [PER]     N small files in DIR/dXXXX/fNNNNNN, PER files per subdir
  flat DIR N           N small files directly in DIR
  list DIR N [PER]     like tree, and print the absolute paths, one per line
  fakemods MODDIR N    N dracut modules MODDIR/50fakeNNNNN; module k depends on
                       fake(k-1) and fake(k//2), check() always succeeds
"""
import os
import sys


def tree(root, n, per, out=None):
    for i in range(n):
        d = os.path.join(root, "d%04d" % (i // per))
        if i % per == 0:
            os.makedirs(d, exist_ok=True)
        p = os.path.join(d, "f%06d" % i)
        with open(p, "w") as f:
            f.write("%d\n" % i)
        if out:
            out.write(p + "\n")


def flat(root, n):
    os.makedirs(root, exist_ok=True)
    for i in range(n):
        with open(os.path.join(root, "f%06d" % i), "w") as f:
            f.write("%d\n" % i)


def fakemods(moddir, n):
    for k in range(n):
        d = os.path.join(moddir, "50fake%05d" % k)
        os.makedirs(d, exist_ok=True)
        deps = sorted({"fake%05d" % j for j in (k - 1, k // 2) if 0 <= j < k})
        with open(os.path.join(d, "module-setup.sh"), "w") as f:
            f.write(
                "#!/bin/bash\n"
                "check() { return 0; }\n"
                'depends() { echo "%s"; }\n'
                "install() { :; }\n" % " ".join(deps)
            )


def main():
    cmd, args = sys.argv[1], sys.argv[2:]
    if cmd == "tree":
        tree(args[0], int(args[1]), int(args[2]) if len(args) > 2 else 100)
    elif cmd == "flat":
        flat(args[0], int(args[1]))
    elif cmd == "list":
        tree(args[0], int(args[1]), int(args[2]) if len(args) > 2 else 100, sys.stdout)
    elif cmd == "fakemods":
        fakemods(args[0], int(args[1]))
    else:
        sys.exit("unknown command " + cmd)


main()
