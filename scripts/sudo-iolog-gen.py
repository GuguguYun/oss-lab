#!/usr/bin/env python3
"""Make sudo I/O log trees for the iolog scale tests.

  sessions ROOT N LAYOUT [--format both|json|legacy] [--users K]
      N small sessions (log and log.json like sudo writes them, timing,
      ttyout).
      LAYOUT: seq      ROOT/00/00/01 (sudo's default %{seq} layout)
              flat     ROOT/s0000001 (all sessions in one directory)
              userdate ROOT/<user>/<YYYYMMDD>/<HHMMSS>-<n>
  long DIR MB RECORD [--winsize-every K] [--suspend-every K]
      one session whose ttyout is MB megabytes written as RECORD-byte
      timing records, with optional winsize / suspend records in between.
  records DIR N
      one session with N one-byte ttyout records.
  deep ROOT DEPTH
      one session DEPTH directories below ROOT (ROOT/d/d/.../d).
"""

import argparse
import json
import os
import sys

BASE_TIME = 1750000000  # 2025-06-15 15:06:40 UTC
B36 = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"


def seq_id(n):
    s = ""
    for _ in range(6):
        n, r = divmod(n, 36)
        s = B36[r] + s
    return s


def fields(i, users):
    user = "u%d" % (i % users)
    cmd = "/usr/bin/cmd%d" % (i % 100)
    return {
        "submituser": user,
        "runuser": "root" if i % 3 else "www-data",
        "rungroup": "root" if i % 5 else "adm",
        "ttyname": "/dev/pts/%d" % (i % 50),
        "submithost": "host%d" % (i % 10),
        "submitcwd": "/home/%s" % user,
        "command": cmd,
        "runargv": [cmd, "-x", str(i)],
        "time": BASE_TIME + i * 60,
        "lines": 24,
        "columns": 80,
    }


def write(dfd, name, data):
    fd = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600, dir_fd=dfd)
    os.write(fd, data)
    os.close(fd)


def loginfo_json(f):
    return json.dumps({
        "timestamp": {"seconds": f["time"], "nanoseconds": 0},
        "columns": f["columns"],
        "command": f["command"],
        "lines": f["lines"],
        "runargv": f["runargv"],
        "runuser": f["runuser"],
        "rungroup": f["rungroup"],
        "submitcwd": f["submitcwd"],
        "submithost": f["submithost"],
        "submituser": f["submituser"],
        "ttyname": f["ttyname"],
    }, indent=4).encode() + b"\n"


def loginfo_legacy(f):
    return ("%d:%s:%s:%s:%s:%d:%d\n%s\n%s\n" % (
        f["time"], f["submituser"], f["runuser"], f["rungroup"], f["ttyname"],
        f["lines"], f["columns"], f["submitcwd"], " ".join(f["runargv"]))).encode()


def make_session(dfd, f, fmt="both", ttyout=b"hello world\r\n"):
    if fmt != "json":
        write(dfd, "log", loginfo_legacy(f))
    if fmt != "legacy":
        write(dfd, "log.json", loginfo_json(f))
    write(dfd, "ttyout", ttyout)
    write(dfd, "timing", b"4 0.000100 %d\n" % len(ttyout))


def mkdirs(root, rel):
    path = os.path.join(root, rel)
    os.makedirs(path, exist_ok=True)
    return os.open(path, os.O_RDONLY | os.O_DIRECTORY)


def cmd_sessions(a):
    os.makedirs(a.root, exist_ok=True)
    for i in range(1, a.n + 1):
        f = fields(i, a.users)
        if a.layout == "seq":
            s = seq_id(i)
            rel = "%s/%s/%s" % (s[0:2], s[2:4], s[4:6])
        elif a.layout == "flat":
            rel = "s%07d" % i
        else:
            import time
            t = time.gmtime(f["time"])
            rel = "%s/%s/%s-%d" % (f["submituser"], time.strftime("%Y%m%d", t),
                                   time.strftime("%H%M%S", t), i)
        dfd = mkdirs(a.root, rel)
        make_session(dfd, f, a.format)
        os.close(dfd)
    if a.layout == "seq":
        with open(os.path.join(a.root, "seq"), "w") as fp:
            fp.write(seq_id(a.n) + "\n")


def cmd_long(a):
    os.makedirs(a.dir, exist_ok=True)
    dfd = os.open(a.dir, os.O_RDONLY | os.O_DIRECTORY)
    f = fields(1, 1)
    write(dfd, "log", loginfo_legacy(f))
    write(dfd, "log.json", loginfo_json(f))
    total = a.mb * 1024 * 1024
    chunk = (b"0123456789abcdefghijklmnopqrstuvwxyz ABCDEFGHIJKLMNOPQRSTUVWXYZ\r\n" * 1024)
    tfd = os.open("ttyout", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600, dir_fd=dfd)
    left = total
    while left > 0:
        n = min(left, len(chunk))
        os.write(tfd, chunk[:n])
        left -= n
    os.close(tfd)
    lines = []
    out = os.open("timing", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600, dir_fd=dfd)
    left = total
    rec = 0
    while left > 0:
        n = min(left, a.record)
        lines.append(b"4 0.000001 %d\n" % n)
        left -= n
        rec += 1
        if a.winsize_every and rec % a.winsize_every == 0:
            lines.append(b"5 0.000001 %d %d\n" % (24 + rec % 40, 80 + rec % 100))
        if a.suspend_every and rec % a.suspend_every == 0:
            lines.append(b"7 0.000001 TSTP\n")
            lines.append(b"7 0.000001 CONT\n")
        if len(lines) >= 65536:
            os.write(out, b"".join(lines))
            lines = []
    os.write(out, b"".join(lines))
    os.close(out)
    os.close(dfd)


def cmd_records(a):
    os.makedirs(a.dir, exist_ok=True)
    dfd = os.open(a.dir, os.O_RDONLY | os.O_DIRECTORY)
    make_session(dfd, fields(1, 1))
    data = (b"abcdefghijklmnopqrstuvwxyz\n" * (a.n // 27 + 1))[:a.n]
    write(dfd, "ttyout", data)
    out = os.open("timing", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600, dir_fd=dfd)
    line = b"4 0.000001 1\n"
    step = 1 << 20
    left = a.n
    while left > 0:
        k = min(left, step)
        os.write(out, line * k)
        left -= k
    os.close(out)
    os.close(dfd)


def cmd_deep(a):
    os.makedirs(a.root, exist_ok=True)
    dfd = os.open(a.root, os.O_RDONLY | os.O_DIRECTORY)
    for _ in range(a.depth):
        try:
            os.mkdir("d", 0o700, dir_fd=dfd)
        except FileExistsError:
            pass
        nfd = os.open("d", os.O_RDONLY | os.O_DIRECTORY, dir_fd=dfd)
        os.close(dfd)
        dfd = nfd
    make_session(dfd, fields(1, 1))
    os.close(dfd)


def main():
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("sessions")
    s.add_argument("root")
    s.add_argument("n", type=int)
    s.add_argument("layout", choices=["seq", "flat", "userdate"])
    s.add_argument("--format", choices=["both", "json", "legacy"], default="both")
    s.add_argument("--users", type=int, default=50)
    s = sub.add_parser("long")
    s.add_argument("dir")
    s.add_argument("mb", type=int)
    s.add_argument("record", type=int)
    s.add_argument("--winsize-every", type=int, default=0)
    s.add_argument("--suspend-every", type=int, default=0)
    s = sub.add_parser("records")
    s.add_argument("dir")
    s.add_argument("n", type=int)
    s = sub.add_parser("deep")
    s.add_argument("root")
    s.add_argument("depth", type=int)
    a = p.parse_args()
    {"sessions": cmd_sessions, "long": cmd_long, "records": cmd_records,
     "deep": cmd_deep}[a.cmd](a)


if __name__ == "__main__":
    sys.exit(main())
