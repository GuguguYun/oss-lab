#!/usr/bin/env python3
"""Write audit rules for scale tests.

usage: daemon-rules.py <kind> <n> <root>

kinds:
  watch    -w <root>/dK/fI -p wa -k wI
  path     -a always,exit -F path=<root>/dK/fI -F perm=wa -F key=pI
  dir      -a always,exit -F dir=<root>/dK -F perm=x -F key=dI   (one per dir)
  syscall  -a always,exit -F arch=b64 -S openat,unlinkat -F uid=U -k sI
  fields   syscall rule with many -F fields and two keys
  mixed    rotate through the kinds above
  dup      syscall rules where every rule appears twice
  user     -a always,user -F uid=U  /  -a never,exclude -F msgtype=... (bounded)

Files for watch/path/dir are expected to exist (see --mkfiles).
"""
import os
import sys

PER_DIR = 100


def fpath(root, i):
    return "%s/d%d/f%d" % (root, i // PER_DIR, i)


def dpath(root, i):
    return "%s/d%d" % (root, i)


def rule(kind, i, root):
    if kind == "watch":
        return "-w %s -p wa -k w%d" % (fpath(root, i), i)
    if kind == "path":
        return "-a always,exit -F path=%s -F perm=wa -F key=p%d" % (fpath(root, i), i)
    if kind == "dir":
        return "-a always,exit -F dir=%s -F perm=x -F key=d%d" % (dpath(root, i), i)
    if kind == "syscall":
        return "-a always,exit -F arch=b64 -S openat,unlinkat -F uid=%d -k s%d" % (100000 + i, i)
    if kind == "fields":
        return ("-a always,exit -F arch=b64 -S openat,openat2,creat,truncate,ftruncate "
                "-F exit=-EACCES -F auid>=1000 -F auid!=unset -F uid=%d -F gid!=%d "
                "-F success=0 -F pers=0 -k f%d -k grp%d" % (100000 + i, i, i, i % 97))
    if kind == "user":
        return "-a always,user -F uid=%d" % (100000 + i)
    raise SystemExit("unknown kind " + kind)


def main():
    kind, n, root = sys.argv[1], int(sys.argv[2]), sys.argv[3]
    out = sys.stdout
    if kind == "mixed":
        kinds = ["watch", "path", "dir", "syscall", "fields"]
        for i in range(n):
            out.write(rule(kinds[i % len(kinds)], i, root) + "\n")
    elif kind == "dup":
        for i in range(n // 2):
            r = rule("syscall", i, root)
            out.write(r + "\n" + r + "\n")
    else:
        for i in range(n):
            out.write(rule(kind, i, root) + "\n")


def mkfiles(n, root):
    for i in range(n):
        d = dpath(root, i // PER_DIR)
        if i % PER_DIR == 0:
            os.makedirs(d, exist_ok=True)
        open(fpath(root, i), "a").close()
    # dir rules use one directory per rule
    for i in range(n):
        os.makedirs(dpath(root, i), exist_ok=True)


if __name__ == "__main__":
    if sys.argv[1] == "--mkfiles":
        mkfiles(int(sys.argv[2]), sys.argv[3])
    else:
        main()
