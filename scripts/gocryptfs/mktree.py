#!/usr/bin/env python3
"""mktree.py make <dir> | compare <a> <b> | mutate <dir>

make: files at block-size boundaries, sparse files, long names (176, 200, 255
bytes), long symlink targets, hard links, empty dirs, deep nesting, unicode.
compare: same names, types, modes, sizes, contents, symlink targets on both
sides? Prints every difference and a summary line.
mutate: appends, truncations, renames and new files in <dir>."""
import hashlib
import os
import stat
import sys


def data(seed, n):
    out = bytearray()
    i = 0
    while len(out) < n:
        out += hashlib.sha256(b"%s-%d" % (seed.encode(), i)).digest()
        i += 1
    return bytes(out[:n])


def make(d):
    os.makedirs(d, exist_ok=True)
    for n in [0, 1, 4095, 4096, 4097, 8192, 65536 + 3, 1048577]:
        with open(os.path.join(d, "size-%d" % n), "wb") as f:
            f.write(data("s%d" % n, n))
    for name in ["L" * 176, "M" * 200, "z" * 255, "üml 中文", "sp ace", ".hidden", "-dash"]:
        with open(os.path.join(d, name), "wb") as f:
            f.write(data(name, 5000))
    with open(os.path.join(d, "sparse"), "wb") as f:
        f.seek(10 << 20)
        f.write(b"end")
    with open(os.path.join(d, "sparse2"), "wb") as f:
        f.write(b"start")
        f.seek(4096 * 3 + 7)
        f.write(b"mid")
        f.truncate(4096 * 100)
    os.symlink("size-1", os.path.join(d, "link"))
    os.symlink("x" * 1000, os.path.join(d, "longtarget"))
    os.symlink("L" * 176, os.path.join(d, "L" * 177))
    os.link(os.path.join(d, "size-4097"), os.path.join(d, "hard"))
    p = d
    for i in range(30):
        p = os.path.join(p, "deep%d" % i)
    os.makedirs(p)
    with open(os.path.join(p, "leaf"), "w") as f:
        f.write("leaf\n")
    os.makedirs(os.path.join(d, "empty"))
    os.makedirs(os.path.join(d, "D" * 200, "E" * 200))
    with open(os.path.join(d, "D" * 200, "E" * 200, "F" * 255), "wb") as f:
        f.write(data("deep", 9000))
    for m in [0o600, 0o640, 0o755, 0o444]:
        fn = os.path.join(d, "mode-%o" % m)
        with open(fn, "w") as f:
            f.write("m")
        os.chmod(fn, m)


def view(root):
    out = {}
    for dp, dns, fns in os.walk(root):
        for n in dns + fns:
            p = os.path.join(dp, n)
            r = os.path.relpath(p, root)
            st = os.lstat(p)
            v = (stat.S_IFMT(st.st_mode), oct(stat.S_IMODE(st.st_mode)))
            if stat.S_ISREG(st.st_mode):
                with open(p, "rb") as f:
                    b = f.read()
                v += (st.st_size, len(b), hashlib.sha256(b).hexdigest()[:16])
            elif stat.S_ISLNK(st.st_mode):
                v += (st.st_size, os.readlink(p))
            out[r] = v
    return out


def compare(a, b):
    va, vb = view(a), view(b)
    bad = 0
    for k in sorted(set(va) | set(vb)):
        if va.get(k) != vb.get(k):
            bad += 1
            if bad <= 20:
                print("DIFF %r: %r != %r" % (k[:80], va.get(k), vb.get(k)))
    print("compare %s %s: %d entries, %d differ" % (a, b, len(va), bad))


def mutate(d):
    with open(os.path.join(d, "size-4096"), "ab") as f:
        f.write(b"appended")
    os.truncate(os.path.join(d, "size-1048577"), 70000)
    os.rename(os.path.join(d, "M" * 200), os.path.join(d, "N" * 200))
    with open(os.path.join(d, "new-file"), "wb") as f:
        f.write(data("new", 12345))
    with open(os.path.join(d, "sparse2"), "r+b") as f:
        f.seek(4096 * 50)
        f.write(b"x" * 10)


if __name__ == "__main__":
    {"make": make, "compare": compare, "mutate": mutate}[sys.argv[1]](*sys.argv[2:])
