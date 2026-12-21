#!/usr/bin/env python3
"""Turn sudo-ldap-run.sh's results.tsv / filters.tsv into markdown.

usage: sudo-ldap-report.py <work dir>
"""
import csv
import math
import re
import sys
from collections import defaultdict

work = sys.argv[1]
rows = list(csv.DictReader(open(work + "/results.tsv"), delimiter="\t"))


def num(v):
    try:
        return float(v)
    except ValueError:
        return None


def cell(r):
    sec, kb = num(r["sec"]), num(r["maxrss_kb"])
    s = "%.2fs %.0fMB" % (sec, kb / 1024) if sec is not None and kb else "—"
    if r["rc"] != "0":
        s += " **rc=%s**" % r["rc"]
    if r["san"] not in ("", "0"):
        s += " **SAN×%s**" % r["san"]
    return s


impls = []
for r in rows:
    if r["impl"] not in impls and r["impl"] not in ("ldapsearch", "id"):
        impls.append(r["impl"])
tiers = []
for r in rows:
    if r["tier"] not in tiers:
        tiers.append(r["tier"])
by = {(r["tier"], r["impl"], r["cmd"]): r for r in rows}
cmds = ["list", "listlong", "listU", "check", "exec", "validate"]

print("| tier | baseline | cmd | " + " | ".join(impls) + " | lines | same output |")
print("|---|---|---|" + "---|" * len(impls) + "---|---|")
for t in tiers:
    base = []
    for impl, cmd in (("ldapsearch", "dump"), ("id", "ids")):
        r = by.get((t, impl, cmd))
        if r:
            base.append("%s %s" % (impl, cell(r)))
    for i, c in enumerate(cmds):
        rs = [by.get((t, impl, c)) for impl in impls]
        if not any(rs):
            continue
        md5 = {r["md5"] for r in rs if r}
        lines = "/".join(sorted({r["lines"] for r in rs if r}))
        print("| %s | %s | %s | %s | %s | %s |" % (
            t if i == 0 else "", "<br>".join(base) if i == 0 else "", c,
            " | ".join(cell(r) if r else "" for r in rs), lines,
            "yes" if len(md5) == 1 else "**no**"))

# growth: exponent k in t ~ n^k between consecutive sizes of a tier kind
print()
print("#### growth exponent (CPU user+sys of the sudo process; 1 = linear)")
print()
kinds = defaultdict(dict)
for t in tiers:
    m = re.match(r"([a-z]+)(\d+)([a-z]*)(\+\w+)?$", t)
    if m:
        kinds[m.group(1) + m.group(3) + (m.group(4) or "")][int(m.group(2))] = t
print("| kind | impl | cmd | sizes | CPU seconds | exponents | RSS MB |")
print("|---|---|---|---|---|---|---|")
for kind, sizes in kinds.items():
    ns = sorted(sizes)
    if len(ns) < 2:
        continue
    for impl in impls + ["ldapsearch", "id"]:
        for c in cmds + ["dump", "ids"]:
            rs = [by.get((sizes[n], impl, c)) for n in ns]
            if not all(rs):
                continue
            cpu = []
            for r in rs:
                u, s = num(r["user"]), num(r["sys"])
                cpu.append(None if u is None else u + s)
            exps = []
            flag = False
            for a in range(len(ns) - 1):
                c0, c1 = cpu[a], cpu[a + 1]
                if c0 is None or c1 is None or max(c0, c1) < 0.05:
                    exps.append("–")
                    continue
                k = math.log(max(c1, 0.01) / max(c0, 0.01)) / math.log(ns[a + 1] / ns[a])
                exps.append("%.2f" % k)
                flag |= k > 1.3 and c1 > 0.5
            print("| %s | %s | %s | %s | %s | %s%s | %s |" % (
                kind, impl, c, " ".join(map(str, ns)),
                " ".join("–" if x is None else "%.2f" % x for x in cpu),
                " ".join(exps), " ⚠" if flag else "",
                " ".join("%.0f" % (num(r["maxrss_kb"]) / 1024) if num(r["maxrss_kb"]) else "–" for r in rs)))

bad = [r for r in rows if r["rc"] != "0" or r["san"] not in ("", "0")]
if bad:
    print()
    print("#### non-zero exits and sanitizer reports")
    print()
    print("| tier | impl | cmd | rc | san | first stderr line |")
    print("|---|---|---|---|---|---|")
    for r in bad:
        print("| %s | %s | %s | %s | %s | `%s` |" % (
            r["tier"], r["impl"], r["cmd"], r["rc"], r["san"],
            r["stderr"].replace("|", "\\|")))

print()
print("#### search filters sent by sudo (sudoers_debug 1, sudo -l)")
print()
print("| tier/impl | searches | longest debug line (bytes) | entries found | netgroup searches |")
print("|---|---|---|---|---|")
for r in csv.DictReader(open(work + "/filters.tsv"), delimiter="\t"):
    print("| %s | %s | %s | %s | %s |" % (r["tier"], r["searches"], r["max_filter_bytes"],
                                         r["entries_found"], r.get("netgroup_searches", "")))
