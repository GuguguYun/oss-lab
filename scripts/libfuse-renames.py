#!/usr/bin/env python3
"""Rename / unlink / link workloads for scripts/libfuse-scale.sh.

  libfuse-renames.py storm <root> <backing> <procs> <ops> <seed>
      <procs> forked workers do <ops> random operations each in <root>/storm
      (8 directories, 64 shared names per directory): same-directory and
      cross-directory renames that may replace an existing file, hard links,
      unlinks, files published by rename over a shared name, files unlinked or
      renamed over while open (read back through the open descriptor), and
      directory renames. Then compares <root>/storm with <backing>/storm.
      Prints one line of "key=value" counters.

  libfuse-renames.py compare <fuse dir> <backing dir>
      Same names, types, sizes, link counts and contents on both sides?

  libfuse-renames.py edges <dir>
      Corner cases in a fresh <dir>, one "case result" line each. Run on the
      FUSE mount and on the backing filesystem and compare.

Contents of the shared files never change after they are published (written
under a private name, then renamed into place), so a descriptor opened on one
must read the same bytes before and after the name is replaced or unlinked.
"""
import ctypes
import errno
import hashlib
import os
import random
import stat
import sys
import time

NDIRS = 8
NNAMES = 64
EXPECTED = {errno.ENOENT, errno.EEXIST, errno.ENOTEMPTY, errno.EISDIR, errno.ENOTDIR}


def ename(e):
    return errno.errorcode.get(e, str(e))


def worker(top, wid, ops, seed, out):
    rnd = random.Random(seed * 1000 + wid)
    cnt = {"ops": 0, "unexpected": 0, "dataerr": 0, "expected_err": 0}
    samples = []
    seq = 0

    def pool():
        return "%s/d%d/f%d" % (top, rnd.randrange(NDIRS), rnd.randrange(NNAMES))

    def priv():
        nonlocal seq
        seq += 1
        return "%s/d%d/p%d_%d" % (top, rnd.randrange(NDIRS), wid, seq)

    def publish(dst):
        tmp = priv()
        tok = ("w%d-%d\n" % (wid, seq)).encode() * rnd.randrange(1, 64)
        fd = os.open(tmp, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o644)
        os.write(fd, tok)
        os.close(fd)
        os.rename(tmp, dst)

    for _ in range(ops):
        op = rnd.randrange(10)
        try:
            if op == 0:      # same directory, may replace
                a = pool()
                os.rename(a, a.rsplit("/", 1)[0] + "/f%d" % rnd.randrange(NNAMES))
            elif op == 1:    # cross directory, may replace
                os.rename(pool(), pool())
            elif op == 2:
                os.link(pool(), pool())
            elif op == 3:
                os.unlink(pool())
            elif op == 4:
                publish(pool())
            elif op == 5:    # open, unlink, read back through the descriptor
                p = priv()
                tok = ("u%d-%d\n" % (wid, seq)).encode() * 50
                fd = os.open(p, os.O_CREAT | os.O_EXCL | os.O_RDWR, 0o644)
                try:
                    os.write(fd, tok)
                    os.unlink(p)
                    os.write(fd, tok)
                    if os.pread(fd, len(tok) * 2, 0) != tok * 2:
                        cnt["dataerr"] += 1
                        samples.append("open-unlink %s" % p)
                finally:
                    os.close(fd)
            elif op == 6:    # open a shared file, replace its name, read again
                a = pool()
                fd = os.open(a, os.O_RDONLY)
                try:
                    before = os.pread(fd, 1 << 16, 0)
                    publish(a)
                    after = os.pread(fd, 1 << 16, 0)
                    if before != after:
                        cnt["dataerr"] += 1
                        samples.append("open-replace %s %r %r" % (a, before[:20], after[:20]))
                finally:
                    os.close(fd)
            elif op == 7:    # open a shared file, unlink it, read again
                a = pool()
                fd = os.open(a, os.O_RDONLY)
                try:
                    before = os.pread(fd, 1 << 16, 0)
                    os.unlink(a)
                    after = os.pread(fd, 1 << 16, 0)
                    if before != after:
                        cnt["dataerr"] += 1
                        samples.append("open-unlink-shared %s" % a)
                finally:
                    os.close(fd)
            elif op == 8:    # directory renames between the directories
                d1 = "%s/d%d/sub%d" % (top, rnd.randrange(NDIRS), rnd.randrange(4))
                d2 = "%s/d%d/sub%d" % (top, rnd.randrange(NDIRS), rnd.randrange(4))
                if rnd.randrange(2):
                    os.mkdir(d1)
                os.rename(d1, d2)
            else:            # remove an empty directory
                os.rmdir("%s/d%d/sub%d" % (top, rnd.randrange(NDIRS), rnd.randrange(4)))
            cnt["ops"] += 1
        except OSError as e:
            if e.errno in EXPECTED:
                cnt["expected_err"] += 1
            else:
                cnt["unexpected"] += 1
                if len(samples) < 20:
                    samples.append("op%d %s %s" % (op, ename(e.errno), e.filename))
    with open(out, "w") as f:
        for k, v in cnt.items():
            f.write("%s %d\n" % (k, v))
        for s in samples:
            f.write("# %s\n" % s)


def digest(p, size):
    """md5 of a regular file; above 16 MiB (fsstress makes huge sparse files)
    only of the first and the last MiB."""
    h = hashlib.md5()
    with open(p, "rb") as f:
        if size <= 16 << 20:
            h.update(f.read())
        else:
            h.update(f.read(1 << 20))
            f.seek(size - (1 << 20))
            h.update(f.read(1 << 20))
    return h.hexdigest()[:8]


def snapshot(top, skip_hidden):
    """{relative path: (type, size, nlink, content)} of everything below top."""
    res = {}
    stack = [""]
    while stack:
        rel = stack.pop()
        try:
            ents = sorted(os.scandir(os.path.join(top, rel)), key=lambda e: e.name)
        except OSError as e:
            res[rel + "/"] = ("err", ename(e.errno))
            continue
        for ent in ents:
            if skip_hidden and ent.name.startswith(".fuse_hidden"):
                continue
            r = os.path.join(rel, ent.name)
            p = os.path.join(top, r)
            try:
                st = os.lstat(p)
                if stat.S_ISDIR(st.st_mode):
                    res[r] = ("dir", st.st_nlink)
                    stack.append(r)
                elif stat.S_ISREG(st.st_mode):
                    res[r] = ("reg", st.st_size, st.st_nlink, digest(p, st.st_size))
                elif stat.S_ISLNK(st.st_mode):
                    res[r] = ("lnk", st.st_nlink, os.readlink(p))
                else:
                    res[r] = ("other", stat.S_IFMT(st.st_mode), st.st_nlink, st.st_rdev)
            except OSError as e:
                res[r] = ("err", ename(e.errno))
    return res


def compare(fuse_top, backing_top, out=sys.stdout):
    """Prints one summary line and up to 20 differences; returns the count."""
    via_fuse = snapshot(fuse_top, skip_hidden=True)
    direct = snapshot(backing_top, skip_hidden=True)
    hidden = sum(1 for _, _, fs in os.walk(backing_top) for n in fs if n.startswith(".fuse_hidden"))
    diff = sorted(k for k in set(via_fuse) | set(direct) if via_fuse.get(k) != direct.get(k))
    out.write("entries=%d mismatch=%d hidden_now=%d\n" % (len(direct), len(diff), hidden))
    for k in diff[:20]:
        out.write("# mismatch: %s fuse=%s backing=%s\n" % (k, via_fuse.get(k), direct.get(k)))
    return len(diff)


def storm(root, backing, procs, ops, seed):
    top = root + "/storm"
    os.mkdir(top)
    for d in range(NDIRS):
        os.mkdir("%s/d%d" % (top, d))
        for n in range(NNAMES):
            with open("%s/d%d/f%d" % (top, d, n), "wb") as f:
                f.write(("init-%d-%d\n" % (d, n)).encode())
    tmpdir = os.environ.get("STORM_TMP", "/tmp")
    pids = []
    t0 = time.time()
    for w in range(procs):
        pid = os.fork()
        if pid == 0:
            try:
                worker(top, w, ops, seed, "%s/storm-%d.out" % (tmpdir, w))
            finally:
                os._exit(0)
        pids.append(pid)
    bad_exit = 0
    for pid in pids:
        _, st = os.waitpid(pid, 0)
        if st != 0:
            bad_exit += 1
    secs = time.time() - t0
    tot = {}
    samples = []
    for w in range(procs):
        try:
            with open("%s/storm-%d.out" % (tmpdir, w)) as f:
                for line in f:
                    if line.startswith("# "):
                        samples.append(line[2:].rstrip())
                    else:
                        k, v = line.split()
                        tot[k] = tot.get(k, 0) + int(v)
        except OSError:
            bad_exit += 1
    time.sleep(1)  # let the releases of the hidden files arrive
    print("secs=%.1f workers_failed=%d ops=%d expected_err=%d unexpected=%d dataerr=%d " % (
        secs, bad_exit, tot.get("ops", 0), tot.get("expected_err", 0),
        tot.get("unexpected", 0), tot.get("dataerr", 0)), end="")
    if backing == "-":
        print("(no backing directory to compare)")
    else:
        compare(top, backing + "/storm")
    for s in samples[:20]:
        print("# sample: " + s)


libc = ctypes.CDLL(None, use_errno=True)
AT_FDCWD = -100
RENAME_NOREPLACE = 1
RENAME_EXCHANGE = 2


def renameat2(a, b, flags):
    if libc.renameat2(AT_FDCWD, a.encode(), AT_FDCWD, b.encode(), flags) != 0:
        e = ctypes.get_errno()
        raise OSError(e, os.strerror(e), a)


def edges(d):
    os.mkdir(d)
    os.chdir(d)

    def mkfile(p, data=b"x"):
        with open(p, "wb") as f:
            f.write(data)

    def rd(p):
        with open(p, "rb") as f:
            return f.read()

    def ftype(p):
        try:
            return "dir" if os.path.isdir(p) and not os.path.islink(p) else ("file" if os.path.exists(p) else "none")
        except OSError as e:
            return ename(e.errno)

    cases = []

    def case(name):
        def deco(fn):
            cases.append((name, fn))
            return fn
        return deco

    @case("dir-into-own-subdir")
    def _():
        os.makedirs("a/b/c")
        os.rename("a", "a/b/c/x")

    @case("dir-into-own-child")
    def _():
        os.makedirs("a2/b")
        os.rename("a2", "a2/b")

    @case("rename-to-self")
    def _():
        mkfile("s")
        os.rename("s", "s")
        return rd("s")

    @case("file-over-nonempty-dir")
    def _():
        mkfile("f1")
        os.makedirs("nd/x")
        os.rename("f1", "nd")

    @case("file-over-empty-dir")
    def _():
        mkfile("f2")
        os.mkdir("ed")
        os.rename("f2", "ed")

    @case("dir-over-file")
    def _():
        os.mkdir("d3")
        mkfile("f3")
        os.rename("d3", "f3")

    @case("dir-over-nonempty-dir")
    def _():
        os.mkdir("d4")
        os.makedirs("d5/x")
        os.rename("d4", "d5")

    @case("dir-over-empty-dir")
    def _():
        os.makedirs("d6/in")
        os.mkdir("d7")
        os.rename("d6", "d7")
        return "%s %s" % (ftype("d6"), sorted(os.listdir("d7")))

    @case("hardlink-over-sibling")
    def _():
        mkfile("h1", b"same")
        os.link("h1", "h2")
        os.rename("h1", "h2")
        return "h1=%s h2=%s nlink=%d" % (ftype("h1"), ftype("h2"), os.lstat("h2").st_nlink)

    @case("hardlink-dir")
    def _():
        os.mkdir("hd")
        os.link("hd", "hd2")

    @case("link-count")
    def _():
        mkfile("l1")
        for i in range(5):
            os.link("l1", "l1.%d" % i)
        os.unlink("l1.0")
        return os.lstat("l1").st_nlink

    @case("noreplace-existing")
    def _():
        mkfile("n1")
        mkfile("n2")
        renameat2("n1", "n2", RENAME_NOREPLACE)

    @case("noreplace-free")
    def _():
        mkfile("n3")
        renameat2("n3", "n4", RENAME_NOREPLACE)
        return "%s %s" % (ftype("n3"), ftype("n4"))

    @case("exchange-file-dir")
    def _():
        mkfile("x1")
        os.mkdir("x2")
        renameat2("x1", "x2", RENAME_EXCHANGE)
        return "x1=%s x2=%s" % (ftype("x1"), ftype("x2"))

    @case("exchange-missing")
    def _():
        mkfile("x3")
        renameat2("x3", "x4", RENAME_EXCHANGE)

    @case("open-unlink-fstat")
    def _():
        fd = os.open("u1", os.O_CREAT | os.O_RDWR, 0o644)
        os.write(fd, b"abc")
        os.unlink("u1")
        st = os.fstat(fd)
        data = os.pread(fd, 10, 0)
        os.close(fd)
        return "nlink=%d size=%d data=%r exists=%s" % (st.st_nlink, st.st_size, data, ftype("u1"))

    @case("open-unlink-recreate")
    def _():
        fd = os.open("u2", os.O_CREAT | os.O_RDWR, 0o644)
        os.write(fd, b"old")
        os.unlink("u2")
        mkfile("u2", b"new")
        os.write(fd, b"er")
        data = os.pread(fd, 10, 0)
        os.close(fd)
        return "fd=%r name=%r" % (data, rd("u2"))

    @case("open-replace-by-rename")
    def _():
        mkfile("r1", b"one")
        mkfile("r2", b"two")
        fd = os.open("r1", os.O_RDWR)
        os.rename("r2", "r1")
        os.pwrite(fd, b"ONE", 0)
        data = os.pread(fd, 10, 0)
        os.close(fd)
        return "fd=%r name=%r" % (data, rd("r1"))

    @case("open-unlink-relink")
    def _():
        fd = os.open("u3", os.O_CREAT | os.O_RDWR, 0o644)
        os.write(fd, b"zzz")
        os.unlink("u3")
        try:
            os.link("/proc/self/fd/%d" % fd, "u3back", follow_symlinks=True)
            r = "linked %r" % rd("u3back")
        except OSError as e:
            r = ename(e.errno)
        os.close(fd)
        return r

    @case("open-dir-rmdir")
    def _():
        os.mkdir("od")
        fd = os.open("od", os.O_RDONLY | os.O_DIRECTORY)
        os.rmdir("od")
        try:
            r = os.listdir(fd)
        except OSError as e:
            r = ename(e.errno)
        try:
            os.open("x", os.O_CREAT | os.O_WRONLY, dir_fd=fd)
            c = "created"
        except OSError as e:
            c = ename(e.errno)
        os.close(fd)
        return "list=%s create=%s" % (r, c)

    @case("name-255")
    def _():
        mkfile("n" * 255)
        return len(os.listdir(".")) > 0

    @case("name-256")
    def _():
        mkfile("n" * 256)

    @case("rename-into-unlinked-dir")
    def _():
        os.mkdir("ud")
        mkfile("uf")
        fd = os.open("ud", os.O_RDONLY | os.O_DIRECTORY)
        os.rmdir("ud")
        try:
            os.rename("uf", "x", dst_dir_fd=fd)
        finally:
            os.close(fd)

    @case("many-links-then-rename-each")
    def _():
        mkfile("m0", b"m")
        for i in range(1, 50):
            os.link("m0", "m%d" % i)
        for i in range(50):
            os.rename("m%d" % i, "mm%d" % i)
        return "nlink=%d left=%d" % (os.lstat("mm0").st_nlink,
                                     len([n for n in os.listdir(".") if n.startswith("m") and not n.startswith("mm")]))

    for name, fn in cases:
        try:
            r = fn()
            print("%s ok %s" % (name, "" if r is None else r))
        except OSError as e:
            print("%s %s" % (name, ename(e.errno)))
        sys.stdout.flush()
    hidden = sorted(n for n in os.listdir(".") if n.startswith(".fuse_hidden"))
    print("visible-hidden-files %d" % len(hidden))


def main():
    cmd = sys.argv[1]
    if cmd == "storm":
        storm(sys.argv[2], sys.argv[3], int(sys.argv[4]), int(sys.argv[5]), int(sys.argv[6]))
    elif cmd == "edges":
        edges(sys.argv[2])
    elif cmd == "compare":
        sys.exit(1 if compare(sys.argv[2], sys.argv[3]) else 0)
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
