#!/usr/bin/env python3
"""Print kernel function prototypes and struct members from `bpftool btf dump file /sys/kernel/btf/vmlinux` (raw).

usage: bpftool btf dump file /sys/kernel/btf/vmlinux | btf-facts.py func:vfs_unlink struct:renamedata ...
"""
import re, sys

types = {}
cur = None
for ln in sys.stdin:
    m = re.match(r"\[(\d+)\] (\w+) '([^']*)'(.*)", ln)
    if m:
        cur = int(m.group(1))
        types[cur] = {"kind": m.group(2), "name": m.group(3), "attrs": m.group(4), "members": []}
        continue
    m = re.match(r"\s+'([^']*)'(?: val=\S+)? ?(?:type_id=(\d+))?", ln)
    if m and cur is not None:
        types[cur]["members"].append((m.group(1), int(m.group(2)) if m.group(2) else None))


def tname(tid, depth=0):
    if tid in (None, 0):
        return "void"
    t = types[tid]
    k = t["kind"]
    if k == "PTR":
        return tname(int(re.search(r"type_id=(\d+)", t["attrs"]).group(1)), depth + 1) + " *"
    if k in ("CONST", "VOLATILE", "TYPEDEF", "RESTRICT", "TYPE_TAG"):
        if k == "TYPEDEF":
            return t["name"]
        return tname(int(re.search(r"type_id=(\d+)", t["attrs"]).group(1)), depth + 1)
    if k in ("STRUCT", "UNION", "FWD", "ENUM"):
        return "%s %s" % (k.lower(), t["name"])
    return t["name"] or k


by_name = {}
for tid, t in types.items():
    by_name.setdefault((t["kind"], t["name"]), []).append(tid)

for q in sys.argv[1:]:
    kind, name = q.split(":", 1)
    if kind == "func":
        ids = by_name.get(("FUNC", name), [])
        if not ids:
            print("func %s: not in BTF" % name)
        for tid in ids:
            proto = int(re.search(r"type_id=(\d+)", types[tid]["attrs"]).group(1))
            ps = ["%s %s" % (tname(ptid), pname) for pname, ptid in types[proto]["members"]]
            print("func %s(%s)" % (name, ", ".join(ps)))
    elif kind == "struct":
        ids = by_name.get(("STRUCT", name), [])
        if not ids:
            fw = by_name.get(("FWD", name), [])
            print("struct %s: %s" % (name, "only a forward declaration" if fw else "not in BTF"))
        for tid in ids[:1]:
            ms = ["%s %s" % (tname(mt), mn) for mn, mt in types[tid]["members"]]
            print("struct %s { %s }" % (name, "; ".join(ms)))
