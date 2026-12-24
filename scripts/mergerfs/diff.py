#!/usr/bin/env python3
"""Differential file-system test for mergerfs.

  diff.py run <ref dir> <test dir> <seed> <steps> <label> <out.jsonl> [--root]
          [--branches b1:b2:...]

Applies the same seeded random sequence of file operations to <ref dir> (a
plain directory on ext4) and to <test dir> (an empty mergerfs mount over one
or more ext4 branches) and compares, after every operation:
  - the result (return value or errno name; bytes read; stat fields),
  - the whole tree under both dirs (names, types, permission bits, sizes,
    owners, link counts, hard-link groups, contents, symlink targets, user.*
    xattrs).
The first difference ends the sequence; it is written to <out.jsonl> with the
operations that led to it. One line per sequence: {"seed", "label", "steps",
"diff": null | {...}}.

With --branches, every entry left in a branch at the end of a sequence that
the mount does not show (a leaked temporary file, a shadowed duplicate) is
recorded as "branch_extra".
"""
import ctypes
import errno
import hashlib
import json
import mmap
import os
import random
import signal
import stat
import sys

libc = ctypes.CDLL("libc.so.6", use_errno=True)
AT_FDCWD = -100
RENAME_NOREPLACE, RENAME_EXCHANGE = 1, 2
# 0, KEEP_SIZE, KEEP_SIZE|PUNCH_HOLE, ZERO_RANGE, ZERO_RANGE|KEEP_SIZE
FALLOC_MODES = [0, 1, 3, 0x10, 0x11]

COMPS = ["a", "b", "f", "g", "d", "z" * 255, "üml"]
MODES_FILE = [0o644, 0o600, 0o755, 0o4755, 0o2755, 0o444, 0o000]
MODES_DIR = [0o755, 0o700, 0o2775, 0o1777, 0o555, 0o3777]
OFFS = [0, 1, 511, 4095, 4096, 4097, 8191, 131072, 131073, 1 << 20, (1 << 20) + 17]
LENS = [1, 100, 4095, 4096, 4097, 9000, 70000]
TIMES = [0, 1, -1, 1500000000_123456789, 4102444800_999999999, -2208988800_000000001]


class Timeout(Exception):
    pass


def _alarm(signum, frame):
    raise Timeout()


signal.signal(signal.SIGALRM, _alarm)


def ename(e):
    return errno.errorcode.get(e, str(e))


def call(fn, *a):
    signal.alarm(30)
    try:
        return ["ok", fn(*a)]
    except OSError as e:
        return ["err", ename(e.errno)]
    except Timeout:
        return ["err", "HANG"]
    finally:
        signal.alarm(0)


def c_call(fn, *a):
    def f():
        r = fn(*a)
        if r != 0:
            raise OSError(ctypes.get_errno(), "")
        return 0
    return call(f)


def data_for(seed, n):
    out = bytearray()
    i = 0
    while len(out) < n:
        out += hashlib.sha256(b"%d-%d" % (seed, i)).digest()
        i += 1
    return bytes(out[:n])


def sha(b):
    return hashlib.sha256(b).hexdigest()[:16]


def stat_view(st, kind="full"):
    v = {"type": stat.S_IFMT(st.st_mode), "perm": oct(stat.S_IMODE(st.st_mode)),
         "uid": st.st_uid, "gid": st.st_gid}
    if not stat.S_ISDIR(st.st_mode):
        v["size"] = st.st_size
        v["nlink"] = st.st_nlink
    return v


def snapshot(root, content=True):
    """Tree under root as {relpath: view}; hard links as groups of paths.
    File contents are hashed only if content is set."""
    out = {}
    inos = {}
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames.sort()
        for name in sorted(dirnames + filenames):
            p = os.path.join(dirpath, name)
            r = os.path.relpath(p, root)
            try:
                st = os.lstat(p)
            except OSError as e:
                out[r] = {"lstat": ename(e.errno)}
                continue
            v = stat_view(st)
            if stat.S_ISREG(st.st_mode):
                inos.setdefault(st.st_ino, []).append(r)
                try:
                    if content:
                        with open(p, "rb") as f:
                            b = f.read()
                        v["data"] = sha(b)
                        v["len"] = len(b)
                except OSError as e:
                    v["data"] = ename(e.errno)
            elif stat.S_ISLNK(st.st_mode):
                v["target"] = os.readlink(p)
            try:
                names = sorted(os.listxattr(p, follow_symlinks=False))
                v["xattr"] = {n: sha(os.getxattr(p, n, follow_symlinks=False))
                              for n in names if n.startswith("user.")}
            except OSError as e:
                v["xattr"] = ename(e.errno)
            out[r] = v
    links = sorted(sorted(g) for g in inos.values() if len(g) > 1)
    return out, links


def seek_violation(fd, wh, off, got):
    """SEEK_DATA / SEEK_HOLE may report a hole as data, but must never skip
    data or point past the end of the file (cp, tar --sparse and rsync rely
    on it)."""
    try:
        size = os.fstat(fd).st_size
        if got > size or got < off:
            return "returned %d for offset %d, file size %d" % (got, off, size)
        if wh == os.SEEK_DATA and got > off:
            skipped = os.pread(fd, got - off, off)
            if skipped.count(0) != len(skipped):
                return "SEEK_DATA from %d skipped non-zero data before %d" % (off, got)
        if wh == os.SEEK_HOLE and got < size:
            b = os.pread(fd, 1, got)
            if b not in (b"", b"\0"):
                return "SEEK_HOLE from %d returned %d, which holds data" % (off, got)
    except OSError as e:
        return None if e.errno == errno.EBADF else "check failed: %s" % ename(e.errno)
    return None


class Seq:
    def __init__(self, ref, test, seed, root):
        self.roots = [ref, test]
        self.rnd = random.Random(seed)
        self.seed = seed
        self.root = root
        self.fds = [{}, {}]
        self.paths = COMPS + [a + "/" + b for a in COMPS[:5] for b in COMPS]
        self.n = 0

    def path(self):
        return self.rnd.choice(self.paths)

    def P(self, side, p):
        return os.path.join(self.roots[side], p)

    def both(self, fn):
        return [fn(0), fn(1)]

    def gen(self):
        """One random operation: (name, args, per-side function)."""
        r = self.rnd
        op = r.choice(["mkdir", "rmdir", "creat", "open", "open", "close", "pwrite", "pwrite",
                       "write", "pread", "ftrunc", "trunc", "fsync", "falloc", "pfalloc",
                       "cfr", "rename", "rename", "link", "unlink", "symlink",
                       "readlink", "chmod", "fchmod", "utime", "setx", "getx", "rmx", "listx",
                       "mkfifo", "stat", "readdir", "seek", "mmapw", "access",
                       "fstat", "chown", "rename", "link", "mkdir"])
        # not generated: renameat2 flags and O_TMPFILE, which mergerfs / the
        # kernel's FUSE do not support (EINVAL / EOPNOTSUPP), so the ext4
        # side would run ahead
        p, q = self.path(), self.path()
        slot = r.randrange(4)
        if op == "mkdir":
            m = r.choice(MODES_DIR)
            return op, [p, oct(m)], lambda s: call(os.mkdir, self.P(s, p), m)
        if op == "rmdir":
            return op, [p], lambda s: call(os.rmdir, self.P(s, p))
        if op == "creat":
            m = r.choice(MODES_FILE)
            return op, [p, oct(m)], lambda s: call(lambda: os.close(os.open(
                self.P(s, p), os.O_CREAT | os.O_WRONLY | os.O_TRUNC | os.O_NONBLOCK, m)) or 0)
        if op == "open":
            fl = r.choice([os.O_RDONLY, os.O_WRONLY, os.O_RDWR]) | r.choice(
                [0, os.O_CREAT, os.O_CREAT | os.O_EXCL, os.O_TRUNC, os.O_APPEND,
                 os.O_CREAT | os.O_APPEND, os.O_CREAT | os.O_TRUNC, os.O_DIRECTORY, os.O_NOFOLLOW])
            m = r.choice(MODES_FILE)

            def f(s):
                old = self.fds[s].pop(slot, None)
                if old is not None:
                    os.close(old)
                res = call(os.open, self.P(s, p), fl | os.O_NONBLOCK, m)
                if res[0] == "ok":
                    self.fds[s][slot] = res[1]
                    res = ["ok", "fd"]
                return res
            return op, [slot, p, fl, oct(m)], f
        if op == "close":
            def f(s):
                fd = self.fds[s].pop(slot, None)
                return ["err", "EBADF"] if fd is None else call(os.close, fd)
            return op, [slot], f

        def fdop(fn):
            def f(s):
                fd = self.fds[s].get(slot)
                if fd is None:
                    return ["err", "nofd"]
                return fn(s, fd)
            return f
        if op in ("pwrite", "write"):
            off, ln = r.choice(OFFS), r.choice(LENS)
            d = data_for(r.randrange(1 << 30), ln)
            if op == "pwrite":
                return op, [slot, off, ln], fdop(lambda s, fd: call(os.pwrite, fd, d, off))
            return op, [slot, ln], fdop(lambda s, fd: call(os.write, fd, d))
        if op == "pread":
            off, ln = r.choice(OFFS), r.choice(LENS + [1 << 21])
            return op, [slot, off, ln], fdop(
                lambda s, fd: (lambda x: x if x[0] == "err" else ["ok", len(x[1]), sha(x[1])])(
                    call(os.pread, fd, ln, off)))
        if op == "ftrunc":
            ln = r.choice(OFFS + [0, 5000, 3 << 20])
            return op, [slot, ln], fdop(lambda s, fd: call(os.ftruncate, fd, ln))
        if op == "trunc":
            ln = r.choice(OFFS + [0, 5000])
            return op, [p, ln], lambda s: call(os.truncate, self.P(s, p), ln)
        if op == "fsync":
            return op, [slot], fdop(lambda s, fd: call(os.fsync, fd))
        if op == "falloc":
            mode, off, ln = r.choice(FALLOC_MODES), r.choice(OFFS), r.choice(LENS)
            return op, [slot, mode, off, ln], fdop(lambda s, fd: c_call(
                libc.fallocate, fd, mode, ctypes.c_long(off), ctypes.c_long(ln)))
        if op == "pfalloc":
            off, ln = r.choice(OFFS), r.choice(LENS)
            return op, [slot, off, ln], fdop(lambda s, fd: call(os.posix_fallocate, fd, off, ln))
        if op == "cfr":
            slot2 = r.randrange(4)
            o1, o2, ln = r.choice(OFFS), r.choice(OFFS), r.choice(LENS)

            def f(s):
                a, b = self.fds[s].get(slot), self.fds[s].get(slot2)
                if a is None or b is None:
                    return ["err", "nofd"]
                return call(os.copy_file_range, a, b, ln, o1, o2)
            return op, [slot, slot2, o1, o2, ln], f
        if op == "rename":
            return op, [p, q], lambda s: call(os.rename, self.P(s, p), self.P(s, q))
        if op == "rename2":
            fl = r.choice([RENAME_NOREPLACE, RENAME_EXCHANGE])
            return op, [p, q, fl], lambda s: c_call(
                libc.renameat2, AT_FDCWD, os.fsencode(self.P(s, p)), AT_FDCWD,
                os.fsencode(self.P(s, q)), fl)
        if op == "link":
            return op, [p, q], lambda s: call(os.link, self.P(s, p), self.P(s, q))
        if op == "unlink":
            return op, [p], lambda s: call(os.unlink, self.P(s, p))
        if op == "symlink":
            # (a 300 byte target gives ENAMETOOLONG on ext4 but ENOENT on
            # mergerfs when walked; recorded separately, kept out of the run)
            # (targets stay inside the test root: "../a" or "/etc/hostname"
            # from a top level link resolve to different places for the
            # two trees)
            t = r.choice(["a", "b/a", "f", "x" * 250, "d" * 176, ""])
            return op, [t, p], lambda s: call(os.symlink, t, self.P(s, p))
        if op == "readlink":
            return op, [p], lambda s: call(os.readlink, self.P(s, p))
        if op == "chmod":
            m = r.choice(MODES_FILE + MODES_DIR)
            return op, [p, oct(m)], lambda s: call(os.chmod, self.P(s, p), m)
        if op == "fchmod":
            m = r.choice(MODES_FILE)
            return op, [slot, oct(m)], fdop(lambda s, fd: call(os.fchmod, fd, m))
        if op == "chown":
            if not self.root:
                return "stat", [p], lambda s: call(lambda: stat_view(os.lstat(self.P(s, p))))
            u, g = r.choice([0, 1001, 65534]), r.choice([0, 1001, 65534, -1])
            return op, [p, u, g], lambda s: call(os.lchown, self.P(s, p), u, g)
        if op == "utime":
            a, m = r.choice(TIMES), r.choice(TIMES)

            def f(s):
                res = call(lambda: os.utime(self.P(s, p), ns=(a, m), follow_symlinks=False))
                if res[0] == "ok":
                    st = os.lstat(self.P(s, p))
                    res = ["ok", st.st_atime_ns, st.st_mtime_ns]
                return res
            return op, [p, a, m], f
        if op == "setx":
            name = "user." + r.choice(["k", "k2", "x" * 100])
            val = data_for(r.randrange(1000), r.choice([0, 10, 1000, 3000]))
            fl = r.choice([0, os.XATTR_CREATE, os.XATTR_REPLACE])
            return op, [p, name, len(val), fl], lambda s: call(
                lambda: os.setxattr(self.P(s, p), name, val, fl, follow_symlinks=False))
        if op == "getx":
            name = "user." + r.choice(["k", "k2", "x" * 100])
            return op, [p, name], lambda s: (lambda x: x if x[0] == "err" else ["ok", sha(x[1])])(
                call(lambda: os.getxattr(self.P(s, p), name, follow_symlinks=False)))
        if op == "rmx":
            name = "user." + r.choice(["k", "k2", "x" * 100])
            return op, [p, name], lambda s: call(
                lambda: os.removexattr(self.P(s, p), name, follow_symlinks=False))
        if op == "listx":
            return op, [p], lambda s: call(lambda: sorted(
                n for n in os.listxattr(self.P(s, p), follow_symlinks=False) if n.startswith("user.")))
        if op == "mkfifo":
            return op, [p], lambda s: call(os.mkfifo, self.P(s, p), 0o644)
        if op == "stat":
            return op, [p], lambda s: call(lambda: stat_view(os.lstat(self.P(s, p))))
        if op == "fstat":
            return op, [slot], fdop(lambda s, fd: call(lambda: stat_view(os.fstat(fd))))
        if op == "readdir":
            return op, [p], lambda s: call(lambda: sorted(os.listdir(self.P(s, p))))
        if op == "seek":
            wh, off = r.choice([os.SEEK_SET, os.SEEK_END, os.SEEK_DATA, os.SEEK_HOLE]), r.choice(OFFS)

            def f(s, fd):
                res = call(os.lseek, fd, off, wh)
                if res[0] != "ok" or wh not in (os.SEEK_DATA, os.SEEK_HOLE):
                    return res
                bad = seek_violation(fd, wh, off, res[1])
                return ["bad", bad] if bad else res
            return op, [slot, wh, off], fdop(f)
        if op == "tmpfile":
            d = r.choice(["", "a", "b"])
            ln = r.choice(LENS)
            dat = data_for(r.randrange(1000), ln)

            def f(s):
                res = call(os.open, self.P(s, d) if d else self.roots[s], os.O_TMPFILE | os.O_RDWR, 0o600)
                if res[0] == "err":
                    return res
                fd = res[1]
                try:
                    os.write(fd, dat)
                    return call(lambda: os.link("/proc/self/fd/%d" % fd, self.P(s, q), follow_symlinks=True))
                finally:
                    os.close(fd)
            return op, [d, q, ln], f
        if op == "mmapw":
            off = r.choice([0, 1, 4095, 4096, 5000])
            d = data_for(r.randrange(1000), r.choice([1, 100, 3000]))

            def f(s):
                fd = self.fds[s].get(slot)
                if fd is None:
                    return ["err", "nofd"]

                def g():
                    size = os.fstat(fd).st_size
                    if size < off + len(d):
                        return "short"
                    m = mmap.mmap(fd, size)
                    try:
                        m[off:off + len(d)] = d
                        m.flush()
                    finally:
                        m.close()
                    return "ok"
                return call(g)
            return op, [slot, off, len(d)], f
        if op == "access":
            m = r.choice([os.R_OK, os.W_OK, os.X_OK, os.R_OK | os.W_OK])
            return op, [p, m], lambda s: call(lambda: os.access(self.P(s, p), m))
        raise AssertionError(op)

    def close_all(self):
        for s in (0, 1):
            for fd in self.fds[s].values():
                try:
                    os.close(fd)
                except OSError:
                    pass
            self.fds[s] = {}


SOFT = {
    # mergerfs' libfuse answers RENAME2 with ENOSYS; the kernel turns that
    # into EINVAL for renameat2 with flags (documented limitation).
    ("rename2", "EINVAL"),
    # the kernel's FUSE has no O_TMPFILE support (EOPNOTSUPP before mergerfs
    # sees the request)
    ("tmpfile", "EOPNOTSUPP"), ("tmpfile", "ENOTSUP"),
}


def soft(op, a, b):
    for x in (a, b):
        if x and x[0] == "err" and (op, x[1]) in SOFT:
            return True
    return False


def branch_extra(test, branches):
    """Entries present in a branch but not visible through the mount."""
    seen = set()
    for dirpath, dirnames, filenames in os.walk(test):
        for name in dirnames + filenames:
            seen.add(os.path.relpath(os.path.join(dirpath, name), test))
    extra = []
    for i, b in enumerate(branches):
        for dirpath, dirnames, filenames in os.walk(b):
            for name in dirnames + filenames:
                r = os.path.relpath(os.path.join(dirpath, name), b)
                if r not in seen:
                    extra.append("b%d:%s" % (i, r))
    return sorted(extra)[:50]


def run(ref, test, seed, steps, label, out, root, branches=()):
    sq = Seq(ref, test, seed, root)
    hist = []
    diff = None
    for i in range(steps):
        name, args, fn = sq.gen()
        a = fn(0)
        b = fn(1)
        hist.append([name, args, a, b])
        if a != b and not soft(name, a, b):
            # SEEK_DATA/SEEK_HOLE may legally report a hole as data.
            if name == "seek" and args[1] in (os.SEEK_DATA, os.SEEK_HOLE) and a[0] == b[0] == "ok":
                pass
            else:
                diff = {"kind": "result", "step": i, "op": name, "args": args, "ref": a, "test": b}
                break
        if b == ["err", "HANG"]:
            diff = {"kind": "hang", "step": i, "op": name, "args": args}
            break
        # metadata after every step, contents every 10 steps and at the end
        content = i % 10 == 9 or i == steps - 1
        sa, sb = snapshot(ref, content), snapshot(test, content)
        if sa != sb:
            ta, tb = sa[0], sb[0]
            keys = sorted(set(ta) | set(tb))
            d = {k: [ta.get(k), tb.get(k)] for k in keys if ta.get(k) != tb.get(k)}
            diff = {"kind": "tree", "step": i, "op": name, "args": args, "paths": d,
                    "links": [sa[1], sb[1]] if sa[1] != sb[1] else None}
            break
    sq.close_all()
    rec = {"seed": seed, "label": label, "steps": len(hist), "diff": diff}
    if branches:
        try:
            ex = branch_extra(test, branches)
        except OSError as e:
            ex = ["walk failed: %s" % ename(e.errno)]
        if ex:
            rec["branch_extra"] = ex
    if diff:
        rec["hist"] = hist[-40:]
    with open(out, "a") as f:
        f.write(json.dumps(rec, default=str) + "\n")
    return diff


def summary(files):
    recs = []
    for fn in files:
        try:
            with open(fn) as f:
                recs += [json.loads(line) for line in f if line.strip()]
        except FileNotFoundError:
            pass
    by = {}
    for r in recs:
        d = r["diff"]
        key = (r["label"], "same") if d is None else (r["label"], d["kind"], d["op"])
        by.setdefault(key, []).append(r)
        if r.get("branch_extra"):
            by.setdefault((r["label"], "branch_extra"), []).append(r)
    print("| label | result | sequences | seeds |")
    print("|---|---|---|---|")
    for k in sorted(by):
        print("| %s | %s | %d | %s |" % (k[0], " ".join(k[1:]), len(by[k]),
                                         " ".join(str(r["seed"]) for r in by[k][:8])))
    print()
    shown = set()
    for r in recs:
        if r.get("branch_extra") and (r["label"], "extra") not in shown:
            shown.add((r["label"], "extra"))
            print("<details><summary>%s seed %d: branch entries not visible in the mount</summary>\n\n```" %
                  (r["label"], r["seed"]))
            print(json.dumps(r["branch_extra"])[:2000])
            print("```\n</details>")
    for r in recs:
        d = r["diff"]
        if d is None:
            continue
        key = (r["label"], d["kind"], d["op"])
        if key in shown:
            continue
        shown.add(key)
        print("<details><summary>%s seed %d: %s at step %d (%s)</summary>\n\n```" %
              (r["label"], r["seed"], d["kind"], d["step"], d["op"]))
        print(json.dumps(d, default=str)[:3000])
        for h in r.get("hist", [])[-12:]:
            print(json.dumps(h, default=str)[:400])
        print("```\n</details>")


def main():
    cmd = sys.argv[1]
    if cmd == "summary":
        summary(sys.argv[2:])
    elif cmd == "run":
        ref, test, seed, steps, label, out = sys.argv[2:8]
        rest = sys.argv[8:]
        root = "--root" in rest
        branches = rest[rest.index("--branches") + 1].split(":") if "--branches" in rest else []
        d = run(ref, test, int(seed), int(steps), label, out, root, branches)
        print("seed %s: %s" % (seed, "same" if d is None else "%s at step %d (%s)" % (d["kind"], d["step"], d["op"])))
    else:
        sys.exit("usage")


if __name__ == "__main__":
    main()
