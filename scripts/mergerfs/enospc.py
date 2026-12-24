#!/usr/bin/env python3
"""mergerfs moveonenospc scenarios (run as root).

  enospc.py <mergerfs bin> <label> <mount options> <out.jsonl> [--as-user tester]

Sets up three fresh 256 MiB ext4 branches (loop images under /var/tmp/mfsb),
mounts mergerfs over them and runs real-world write patterns that overflow a
branch while the pool still has room, so moveonenospc has to move the file to
another branch in the middle of the writes. After each scenario every file is
checked through the mount and on the branches:
  - content (sha256) and size equal to what the application wrote,
  - the file exists on exactly one branch, owned by the writer,
  - no branch holds anything the mount does not show (leaked temp files).

Scenarios (b1 is first in the branch list; category.create=ff puts new files on
it; b1 is pre-filled directly on the branch so that only ~8 MiB are left):
  seq        one writer, 1 MiB write()s, 24 MiB file
  append     O_APPEND writer, 300 KiB writes, 24 MiB file
  parallel   4 threads, own file each, 12 MiB each
  twowriters two O_WRONLY handles on one file writing alternate 1 MiB slots
  reader     a reader holds the file open, the writer appends past the branch
             end, then a new handle reads the file and a second writer appends
  reader2    the writer opens first, a reader opens second (SABnzbd's direct
             unpack, tail -f); the writer appends past the branch end; the
             already open reader then reads the whole file
  twomoves   an existing 64 KiB file on b1 (1 MiB left) gets 40 MiB appended;
             b2 has 16 MiB left; minfreespace=4M keeps b1 out once it is full,
             moveonenospc=lfs picks b2 first, so the file has to move
             b1 -> b2 and then again b2 -> b3
"""
import hashlib
import json
import os
import pwd
import subprocess
import sys
import threading
import time

IMG = "/var/tmp/mfsb"
MNT = "/mnt/mfs-enospc"
MiB = 1 << 20


def data(tag, n):
    out = bytearray()
    i = 0
    while len(out) < n:
        out += hashlib.sha256(b"%s-%d" % (tag.encode(), i)).digest() * 64
        i += 1
    return bytes(out[:n])


def sh(*a, check=True):
    return subprocess.run(a, check=check, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)


def mounted(p):
    with open("/proc/self/mounts") as f:
        return any(line.split()[1] == p for line in f)


def setup_branches():
    os.makedirs(IMG, exist_ok=True)
    br = []
    for i in (1, 2, 3):
        mp = "%s/b%d" % (IMG, i)
        img = "%s/b%d.img" % (IMG, i)
        if mounted(mp):
            sh("umount", mp)
        if os.path.exists(img):
            os.unlink(img)
        sh("truncate", "-s", "256M", img)
        sh("mkfs.ext4", "-q", "-F", "-m", "0", img)
        os.makedirs(mp, exist_ok=True)
        sh("mount", "-o", "loop", img, mp)
        os.chmod(mp, 0o777)
        br.append(mp)
    return br


def fill(branch, leave):
    st = os.statvfs(branch)
    avail = st.f_bavail * st.f_frsize
    n = max(0, avail - leave)
    with open(os.path.join(branch, ".filler"), "wb") as f:
        chunk = b"\0" * MiB
        while n > 0:
            k = min(n, MiB)
            f.write(chunk[:k])
            n -= k
        f.flush()
        os.fsync(f.fileno())


def mount(binary, branches, opts, log):
    os.makedirs(MNT, exist_ok=True)
    p = subprocess.Popen([binary, "-f", "-o", opts, ":".join(branches), MNT],
                         stdout=log, stderr=subprocess.STDOUT)
    for _ in range(100):
        if mounted(MNT):
            return p
        time.sleep(0.1)
    p.kill()
    raise RuntimeError("mount did not come up")


def umount(p):
    for _ in range(20):
        if sh("umount", MNT, check=False).returncode == 0:
            break
        time.sleep(0.5)
    else:
        sh("umount", "-l", MNT, check=False)
    try:
        p.wait(timeout=30)
    except subprocess.TimeoutExpired:
        p.kill()
        p.wait()
    return p.returncode


def as_user(uid, gid, fn):
    """Run fn in a child with the given credentials; returns its result dict."""
    r, w = os.pipe()
    pid = os.fork()
    if pid == 0:
        os.close(r)
        res = {}
        try:
            if uid != 0:
                os.setgroups([])
                os.setresgid(gid, gid, gid)
                os.setresuid(uid, uid, uid)
            res = fn()
        except Exception as e:  # report, the parent decides
            res = {"exception": repr(e)}
        os.write(w, json.dumps(res).encode())
        os.close(w)
        os._exit(0)
    os.close(w)
    buf = b""
    while True:
        b = os.read(r, 65536)
        if not b:
            break
        buf += b
    os.close(r)
    os.waitpid(pid, 0)
    return json.loads(buf or b"{}")


def write_all(fd, buf, errs):
    off = 0
    while off < len(buf):
        try:
            n = os.write(fd, buf[off:])
        except OSError as e:
            errs.append(os.strerror(e.errno))
            return off
        if n <= 0:
            errs.append("short write 0")
            return off
        off += n
    return off


# ---- scenarios: each returns {"files": {name: expected bytes}, "errors": [...], "notes": {...}}

def sc_seq():
    exp = data("seq", 24 * MiB)
    errs = []
    fd = os.open(MNT + "/seq.bin", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
    for i in range(0, len(exp), MiB):
        write_all(fd, exp[i:i + MiB], errs)
    os.close(fd)
    return {"files": {"seq.bin": exp}, "errors": errs}


def sc_append():
    exp = data("app", 24 * MiB)
    errs = []
    fd = os.open(MNT + "/append.log", os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644)
    step = 300 * 1024
    for i in range(0, len(exp), step):
        write_all(fd, exp[i:i + step], errs)
    os.close(fd)
    return {"files": {"append.log": exp}, "errors": errs}


def sc_parallel():
    files = {"par%d.bin" % t: data("par%d" % t, 12 * MiB) for t in range(4)}
    errs = []

    def worker(name):
        fd = os.open(MNT + "/" + name, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
        b = files[name]
        for i in range(0, len(b), 256 * 1024):
            write_all(fd, b[i:i + 256 * 1024], errs)
        os.close(fd)
    th = [threading.Thread(target=worker, args=(n,)) for n in files]
    for t in th:
        t.start()
    for t in th:
        t.join()
    return {"files": files, "errors": errs}


def sc_twowriters():
    slots = 24
    exp = data("two", slots * MiB)
    errs = []
    p = MNT + "/two.bin"
    h1 = os.open(p, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
    h2 = os.open(p, os.O_WRONLY)
    for s in range(slots):
        fd = h1 if s % 2 == 0 else h2
        try:
            os.pwrite(fd, exp[s * MiB:(s + 1) * MiB], s * MiB)
        except OSError as e:
            errs.append("slot %d: %s" % (s, os.strerror(e.errno)))
    os.close(h1)
    os.close(h2)
    return {"files": {"two.bin": exp}, "errors": errs}


def sc_reader():
    head = data("rdh", 64 * 1024)
    body = data("rdb", 20 * MiB)
    tail = data("rdt", 2 * MiB)
    errs = []
    notes = {}
    p = MNT + "/reader.log"
    with open(p, "wb") as f:
        f.write(head)
    hr = os.open(p, os.O_RDONLY)          # e.g. tail -f, a media scanner
    hw = os.open(p, os.O_WRONLY | os.O_APPEND)
    for i in range(0, len(body), MiB):
        write_all(hw, body[i:i + MiB], errs)
    os.close(hw)
    # a new reader after the move
    with open(p, "rb") as f:
        got = f.read()
    notes["new_reader_len"] = len(got)
    notes["new_reader_ok"] = got == head + body
    notes["stat_size"] = os.stat(p).st_size
    # a second writer appends
    hw2 = os.open(p, os.O_WRONLY | os.O_APPEND)
    write_all(hw2, tail, errs)
    os.close(hw2)
    os.close(hr)
    return {"files": {"reader.log": head + body + tail}, "errors": errs, "notes": notes}


def sc_reader2():
    head = data("r2h", 64 * 1024)
    body = data("r2b", 20 * MiB)
    errs = []
    notes = {}
    p = MNT + "/reader2.log"
    hw = os.open(p, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644)
    write_all(hw, head, errs)
    hr = os.open(p, os.O_RDONLY)
    for i in range(0, len(body), MiB):
        write_all(hw, body[i:i + MiB], errs)
    got = b""
    while True:
        b = os.pread(hr, MiB, len(got))
        if not b:
            break
        got += b
    notes["open_reader_len"] = len(got)
    notes["open_reader_ok"] = got == head + body
    notes["fstat_reader_size"] = os.fstat(hr).st_size
    os.close(hr)
    os.close(hw)
    return {"files": {"reader2.log": head + body}, "errors": errs, "notes": notes}


def sc_twomoves():
    # twomoves.bin already exists on b1 (64 KiB, written there directly)
    body = data("tm", 40 * MiB)
    errs = []
    fd = os.open(MNT + "/twomoves.bin", os.O_WRONLY | os.O_APPEND)
    for i in range(0, len(body), MiB):
        write_all(fd, body[i:i + MiB], errs)
    os.close(fd)
    return {"files": {"twomoves.bin": None}, "errors": errs}


# name, function, MiB left on each pre-filled branch, extra mount options
SCEN = [("seq", sc_seq, {0: 8}, ""), ("append", sc_append, {0: 8}, ""),
        ("parallel", sc_parallel, {0: 8}, ""), ("twowriters", sc_twowriters, {0: 8}, ""),
        ("reader", sc_reader, {0: 8}, ""), ("reader2", sc_reader2, {0: 8}, ""),
        ("twomoves", sc_twomoves, {0: 1, 1: 16}, ",minfreespace=4M,moveonenospc=lfs")]

# files written directly on b1 before mounting: (name, content)
PRECREATE = {"twomoves": ("twomoves.bin", None)}


def check(branches, files, uid):
    out = {}
    for name, exp in files.items():
        r = {}
        try:
            with open(MNT + "/" + name, "rb") as f:
                got = f.read()
            r["len"] = len(got)
            r["ok"] = got == exp
            if not r["ok"] and len(got) == len(exp):
                bad = [i for i in range(0, len(exp), MiB) if got[i:i + MiB] != exp[i:i + MiB]]
                r["bad_mib"] = bad[:20]
            elif not r["ok"]:
                n = min(len(got), len(exp))
                r["first_diff"] = next((i for i in range(0, n, 4096) if got[i:i + 4096] != exp[i:i + 4096]), n)
        except OSError as e:
            r["err"] = os.strerror(e.errno)
        on = [i for i, b in enumerate(branches) if os.path.lexists(os.path.join(b, name))]
        r["branches"] = on
        try:
            r["uid"] = os.stat(MNT + "/" + name).st_uid
        except OSError:
            pass
        r["uid_ok"] = r.get("uid") == uid
        out[name] = r
    # anything on a branch that the mount does not show
    visible = set(os.listdir(MNT))
    extra = []
    for i, b in enumerate(branches):
        for n in os.listdir(b):
            if n in (".filler", "lost+found"):
                continue
            if n not in visible:
                extra.append("b%d:%s" % (i + 1, n))
    return out, extra


def main():
    binary, label, opts, outp = sys.argv[1:5]
    uid, gid = 0, 0
    if "--as-user" in sys.argv:
        pw = pwd.getpwnam(sys.argv[sys.argv.index("--as-user") + 1])
        uid, gid = pw.pw_uid, pw.pw_gid
        opts += ",allow_other"
    logp = outp + ".%s.log" % label
    only = sys.argv[sys.argv.index("--only") + 1].split(",") if "--only" in sys.argv else None
    for name, fn, fills, xopts in SCEN:
        if only and name not in only:
            continue
        br = setup_branches()
        if name in PRECREATE:
            fname, _ = PRECREATE[name]
            with open(os.path.join(br[0], fname), "wb") as f:
                f.write(data("tmh", 64 * 1024))
            os.chown(os.path.join(br[0], fname), uid, gid)
        for bi, left in fills.items():
            fill(br[bi], left * MiB)
        with open(logp, "a") as log:
            log.write("=== %s\n" % name)
            log.flush()
            p = mount(binary, br, opts + xopts, log)
            os.chmod(MNT, 0o777)
            t0 = time.time()
            res = as_user(uid, gid, lambda: {k: v for k, v in fn().items() if k != "files"})
            dt = time.time() - t0
            exp = EXPECTED.get(name, {})
            files, extra = check(br, exp, uid)
            free = [os.statvfs(b).f_bavail * os.statvfs(b).f_frsize // MiB for b in br]
            rc = umount(p)
        # what actually reached the disks, after mergerfs is gone
        for fname, want in exp.items():
            disk = []
            for i, b in enumerate(br):
                fp = os.path.join(b, fname)
                if os.path.lexists(fp):
                    with open(fp, "rb") as f:
                        got = f.read()
                    disk.append({"branch": i, "len": len(got), "ok": got == want})
            files[fname]["disk"] = disk
        rec = {"label": label, "scenario": name, "secs": round(dt, 2), "errors": res.get("errors"),
               "exception": res.get("exception"), "notes": res.get("notes"),
               "files": files, "branch_extra": extra, "free_mib": free, "mergerfs_rc": rc}
        rec["disk_ok"] = all(len(f["disk"]) == 1 and f["disk"][0]["ok"] for f in files.values())
        rec["pass"] = (not res.get("exception") and not res.get("errors") and rec["disk_ok"]
                       and all(f.get("ok") and len(f["branches"]) == 1 and f["uid_ok"] for f in files.values())
                       and not extra
                       and all(v is not False for k, v in (res.get("notes") or {}).items() if k.endswith("_ok")))
        with open(outp, "a") as f:
            f.write(json.dumps(rec) + "\n")
        short = {k: rec[k] for k in ("errors", "exception", "notes")}
        if short["errors"]:
            short["errors"] = "%d x %s" % (len(short["errors"]), short["errors"][0])
        short["files"] = {n: {k: v for k, v in f.items() if k in ("len", "ok", "branches", "disk")}
                          for n, f in files.items()}
        print("%-13s %-10s %s disk_ok=%s %s" % (label, name, "PASS" if rec["pass"] else "FAIL", rec["disk_ok"],
                                              "" if rec["pass"] else json.dumps(short)[:700]))
    for b in ["%s/b%d" % (IMG, i) for i in (1, 2, 3)]:
        sh("umount", b, check=False)


# expected contents are deterministic; compute them in the parent too
EXPECTED = {}


def _expected():
    # mirror the scenario generators (kept in sync by construction)
    EXPECTED["seq"] = {"seq.bin": data("seq", 24 * MiB)}
    EXPECTED["append"] = {"append.log": data("app", 24 * MiB)}
    EXPECTED["parallel"] = {"par%d.bin" % t: data("par%d" % t, 12 * MiB) for t in range(4)}
    EXPECTED["twowriters"] = {"two.bin": data("two", 24 * MiB)}
    EXPECTED["reader"] = {"reader.log": data("rdh", 64 * 1024) + data("rdb", 20 * MiB) + data("rdt", 2 * MiB)}
    EXPECTED["reader2"] = {"reader2.log": data("r2h", 64 * 1024) + data("r2b", 20 * MiB)}
    EXPECTED["twomoves"] = {"twomoves.bin": data("tmh", 64 * 1024) + data("tm", 40 * MiB)}


_expected()

if __name__ == "__main__":
    main()
