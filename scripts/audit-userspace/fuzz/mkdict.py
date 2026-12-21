#!/usr/bin/env python3
"""Build a libFuzzer dictionary from the audit-userspace source tables.

usage: mkdict.py SRCDIR OUTFILE
"""
import glob
import os
import re
import sys

src, out = sys.argv[1], sys.argv[2]
tokens = set()

for path in glob.glob(os.path.join(src, "lib", "msg_typetab.h")):
    for m in re.finditer(r'^_S\(\s*\w+\s*,\s*"([^"]+)"', open(path).read(), re.M):
        tokens.add("type=%s " % m.group(1))
for path in [os.path.join(src, "auparse", "typetab.h")]:
    for m in re.finditer(r'^_S\(\s*\w+\s*,\s*"([^"]+)"', open(path).read(), re.M):
        tokens.add(" %s=" % m.group(1))
# A sample of interpreted values from the other tables (syscall names are
# not needed: the logs carry numbers).
for path in glob.glob(os.path.join(src, "auparse", "*tab.h")):
    if path.endswith("typetab.h"):
        continue
    for m in re.finditer(r'"([^"]{2,24})"', open(path).read()):
        tokens.add(m.group(1))

tokens.update([
    "msg=audit(", "msg=audit(1700000000.000:1): ", "): ", "node=", "type=",
    "\x1d", "'", "\"", "=", " ", "\n", "(null)", "(none)", "?", "unset",
    "4294967295", "-1", "0x", "proctitle=", "saddr=", "a0=", "a1=", "a2=",
    "a3=", "argc=", "a0_len=", "a0[0]=", "a1[1]=", "name=", "cwd=", "exe=",
    "comm=", "msg='", "res=success'", "res=failed'", "key=", "items=",
    "item=", "syscall=", "arch=", "arch=c000003e", "arch=40000003",
    "nametype=", "data=", "cmd=", "avc:  denied  { ", " } for ",
    "scontext=", "tcontext=", "tclass=", "op=", "acct=", "terminal=",
    "addr=", "hostname=", "ses=", "auid=", "uid=", "pid=", "ppid=",
    "type=EOE ", "type=SYSCALL ", "type=PATH ", "type=CWD ",
    "type=PROCTITLE ", "type=EXECVE ", "type=SOCKADDR ", "type=AVC ",
    "ARCH=", "SYSCALL=", "AUID=", "UID=", "SADDR=", "{ ", " }",
    "subj=", "obj=", "fam=", "laddr=", "lport=", "path=", "inode=",
])


def esc(t):
    r = []
    for c in t.encode("latin-1", "replace"):
        if c in (0x22, 0x5c) or c < 0x20 or c > 0x7e:
            r.append("\\x%02X" % c)
        else:
            r.append(chr(c))
    return "".join(r)


with open(out, "w") as f:
    for i, t in enumerate(sorted(tokens)):
        f.write('k%d="%s"\n' % (i, esc(t)))
print("wrote %d tokens to %s" % (len(tokens), out))
