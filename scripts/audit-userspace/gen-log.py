#!/usr/bin/env python3
"""Write a synthetic audit log.

Each syscall event is SYSCALL, CWD, PATH x (records-4), PROCTITLE, EOE, the
shape the kernel writes for a watched open().  Timestamps advance so that
the log holds --rate events per second.

--orphan-every S adds a standalone BPF record (op=UNLOAD, no EOE) every S
seconds of log time, like the ones systemd causes when it unloads cgroup
programs outside of a syscall.
--user-every K makes every K-th event a one-record USER_CMD event.
--enriched appends the 0x1d separated interpretations like
log_format = ENRICHED does.
--nodes K writes each time stamp and serial K times, with node=h0..h<K-1>,
like an aggregated log.
--shuffle W shuffles the lines within blocks of W lines (fixed seed), so
records of an event are interleaved, out of order and sometimes later
than the end of event timeout.
"""
import argparse
import random
import sys

p = argparse.ArgumentParser()
p.add_argument("--events", type=int, required=True)
p.add_argument("--rate", type=float, default=1000.0)
p.add_argument("--records", type=int, default=5)
p.add_argument("--orphan-every", type=float, default=0.0)
p.add_argument("--user-every", type=int, default=0)
p.add_argument("--uids", type=int, default=50)
p.add_argument("--uid-base", type=int, default=1000)
p.add_argument("--paths", type=int, default=1000)
p.add_argument("--keys", type=int, default=4)
p.add_argument("--enriched", action="store_true")
p.add_argument("--nodes", type=int, default=1)
p.add_argument("--shuffle", type=int, default=0)
p.add_argument("--start", type=float, default=1767225600.0)
p.add_argument("--out", required=True)
a = p.parse_args()

GS = "\x1d"
SYSCALLS = [(257, "openat"), (59, "execve"), (2, "open"), (87, "unlink"),
            (82, "rename"), (90, "chmod"), (42, "connect")]
nrec = max(a.records, 3)
npath = max(nrec - 4, 0)

out = open(a.out, "w", buffering=1 << 20)
block = []
rng = random.Random(1)


def flush():
    rng.shuffle(block)
    out.write("".join(block))
    block.clear()


def w(line):
    if a.nodes > 1:
        line = "node=h%d %s" % (i % a.nodes, line)
    if a.shuffle:
        block.append(line)
        if len(block) >= a.shuffle:
            flush()
    else:
        out.write(line)


serial = 1000
next_orphan = a.start + a.orphan_every if a.orphan_every > 0 else None
step = 1.0 / a.rate
i = 0
for i in range(a.events):
    g = i // a.nodes
    t = a.start + g * step
    while next_orphan is not None and next_orphan <= t:
        serial += 1
        w("type=BPF msg=audit(%.3f:%d): prog-id=%d op=UNLOAD\n"
          % (next_orphan, serial, serial % 100000))
        next_orphan += a.orphan_every
    if i % a.nodes == 0:
        serial += 1
    ts = "%.3f:%d" % (t, serial)
    uid = a.uid_base + (i * 7919) % a.uids
    pid = 1000 + i % 30000
    if a.user_every and i % a.user_every == 0:
        line = ("type=USER_CMD msg=audit(%s): pid=%d uid=%d auid=%d ses=%d "
                "subj=unconfined msg='cwd=\"/home/u%d\" cmd=6C73202D6C "
                "exe=\"/usr/bin/sudo\" terminal=pts/0 res=success'"
                % (ts, pid, uid, uid, i % 500, uid))
        if a.enriched:
            line += GS + 'UID="u%d" AUID="u%d"' % (uid, uid)
        w(line + "\n")
        continue
    sc, name = SYSCALLS[i % len(SYSCALLS)]
    key = "k%d" % (i % a.keys)
    line = ("type=SYSCALL msg=audit(%s): arch=c000003e syscall=%d "
            "success=yes exit=3 a0=ffffff9c a1=7ffd%08x a2=80000 a3=0 "
            "items=%d ppid=1 pid=%d auid=%d uid=%d gid=%d euid=%d suid=%d "
            "fsuid=%d egid=%d sgid=%d fsgid=%d tty=pts0 ses=%d comm=\"cat\" "
            "exe=\"/usr/bin/cat\" subj=unconfined key=\"%s\""
            % (ts, sc, i & 0xffffffff, npath, pid, uid, uid, uid, uid, uid,
               uid, uid, uid, uid, i % 500, key))
    if a.enriched:
        line += (GS + 'ARCH=x86_64 SYSCALL=%s AUID="u%d" UID="u%d" '
                 'GID="g%d" EUID="u%d" SUID="u%d" FSUID="u%d" EGID="g%d" '
                 'SGID="g%d" FSGID="g%d"'
                 % (name, uid, uid, uid, uid, uid, uid, uid, uid, uid))
    w(line + "\n")
    w('type=CWD msg=audit(%s): cwd="/home/u%d"\n' % (ts, uid))
    for j in range(npath):
        pth = (i * 31 + j) % a.paths
        line = ('type=PATH msg=audit(%s): item=%d name="/srv/data/d%d/f%d" '
                'inode=%d dev=08:01 mode=0100644 ouid=%d ogid=%d rdev=00:00 '
                'nametype=NORMAL cap_fp=0 cap_fi=0 cap_fe=0 cap_fver=0 '
                'cap_frootid=0'
                % (ts, j, pth % 97, pth, 100000 + pth, uid, uid))
        if a.enriched:
            line += GS + 'OUID="u%d" OGID="g%d"' % (uid, uid)
        w(line + "\n")
    w("type=PROCTITLE msg=audit(%s): proctitle=636174002F7372762F64617461\n"
      % ts)
    w("type=EOE msg=audit(%s): \n" % ts)
if block:
    flush()
out.close()
