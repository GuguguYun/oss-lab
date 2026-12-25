#!/usr/bin/env python3
"""Compare two ab.sh result directories (scan8 distro).

usage: report.py <dirA> <labelA> <dirB> <labelB> <image> <cm>

Prints markdown: a table of every probe (rc, wall time, whether normalised
stdout / stderr match) and unified diffs for the probes that differ. Also
compares selected `inspect` fields of the containers each version created.
"""
import difflib
import json
import os
import re
import sys

da, la, db, lb, image, cm = sys.argv[1:7]
home = os.environ.get("HOME", "/home/runner")


def norm(text, label):
    t = text.replace("\r", "")
    t = re.sub(r"ab%s-" % re.escape(label), "abL-", t)
    t = re.sub(r"(ab-bin-|abhome-|ab-asm-bin-|ab-hostonly-|abtmp|ab dir |ab-no-such-box-)%s" % re.escape(label), r"\1L", t)
    t = re.sub(r"/dbx%s\b" % re.escape(label), "/dbxL", t)
    t = re.sub(r"\b\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2}\b", "TS", t)
    t = re.sub(r"\b[0-9a-f]{64}\b", "ID64", t)
    t = re.sub(r"\b[0-9a-f]{12}\b", "ID12", t)
    t = re.sub(r"elapsed=\d+", lambda m: m.group(0), t)
    return t


def read(d, name, ext, label):
    p = os.path.join(d, name + ext)
    if not os.path.exists(p):
        return None
    with open(p, errors="replace") as f:
        return norm(f.read(), label)


def meta(d, name):
    p = os.path.join(d, name + ".meta")
    out = {}
    if os.path.exists(p):
        for line in open(p):
            k, _, v = line.strip().partition("=")
            out[k] = v
    return out


names = sorted({f[:-5] for f in os.listdir(da) if f.endswith(".meta")} |
               {f[:-5] for f in os.listdir(db) if f.endswith(".meta")},
               key=lambda n: (min([os.path.getmtime(os.path.join(d, n + ".meta"))
                                   for d in (da, db) if os.path.exists(os.path.join(d, n + ".meta"))]), n))

print(f"### {image} / {cm}: {la} vs {lb}\n")
print(f"| probe | rc {la} | rc {lb} | s {la} | s {lb} | stdout | stderr |")
print("|---|---|---|---|---|---|---|")
details = []
for n in names:
    ma, mb = meta(da, n), meta(db, n)
    oa, ob = read(da, n, ".out", la), read(db, n, ".out", lb)
    ea, eb = read(da, n, ".err", la), read(db, n, ".err", lb)
    same_o = "same" if oa == ob else "**DIFF**"
    same_e = "same" if ea == eb else "diff"
    rca, rcb = ma.get("rc", "-"), mb.get("rc", "-")
    mark = " **!**" if rca != rcb else ""
    print(f"| {n}{mark} | {rca} | {rcb} | {ma.get('secs','-')} | {mb.get('secs','-')} | {same_o} | {same_e} |")
    if oa != ob or rca != rcb or ea != eb:
        details.append((n, oa or "", ob or "", ea or "", eb or ""))

print()
for n, oa, ob, ea, eb in details:
    print(f"<details><summary>{n}</summary>\n")
    print("```diff")
    d = list(difflib.unified_diff(oa.splitlines(), ob.splitlines(), f"{la}/stdout", f"{lb}/stdout", lineterm="", n=2))
    print("\n".join(d[:80]) if d else "(stdout identical)")
    print("```")
    if ea != eb:
        print(f"stderr {la} (tail):\n```\n" + "\n".join(ea.splitlines()[-12:]) + "\n```")
        print(f"stderr {lb} (tail):\n```\n" + "\n".join(eb.splitlines()[-12:]) + "\n```")
    print("</details>\n")


def inspect_fields(path, label):
    try:
        data = json.load(open(path))
    except Exception:
        return None
    if isinstance(data, list):
        if not data:
            return None
        data = data[0]
    cfg = data.get("Config", {}) or {}
    hc = data.get("HostConfig", {}) or {}
    mounts = []
    for m in data.get("Mounts", []) or []:
        mounts.append("%s -> %s %s %s" % (m.get("Source"), m.get("Destination"),
                                          "rw" if m.get("RW") else "ro", ",".join(m.get("Options") or []) or m.get("Propagation", "")))
    f = {
        "Entrypoint": cfg.get("Entrypoint"),
        "Cmd": cfg.get("Cmd"),
        "User": cfg.get("User"),
        "Hostname": cfg.get("Hostname"),
        "Env": sorted(cfg.get("Env") or []),
        "Labels": sorted((cfg.get("Labels") or {}).items()),
        "Mounts": sorted(mounts),
        "IpcMode": hc.get("IpcMode"),
        "NetworkMode": hc.get("NetworkMode"),
        "PidMode": hc.get("PidMode"),
        "Privileged": hc.get("Privileged"),
        "SecurityOpt": sorted(hc.get("SecurityOpt") or []),
        "Ulimits": sorted(json.dumps(u, sort_keys=True) for u in (hc.get("Ulimits") or [])),
        "UsernsMode": hc.get("UsernsMode"),
        "Devices": sorted(json.dumps(x, sort_keys=True) for x in (hc.get("Devices") or [])),
        "Tmpfs": hc.get("Tmpfs"),
        "CapAdd": sorted(hc.get("CapAdd") or []),
    }
    return json.loads(norm(json.dumps(f, indent=1, ensure_ascii=False), label))


ins = sorted({f for f in os.listdir(da) if f.endswith(".inspect.json")} | {f for f in os.listdir(db) if f.endswith(".inspect.json")})
if ins:
    print("#### container inspect differences\n")
for f in ins:
    a = inspect_fields(os.path.join(da, f), la)
    b = inspect_fields(os.path.join(db, f), lb)
    if a == b:
        print(f"- {f}: identical")
        continue
    print(f"<details><summary>{f}</summary>\n\n```diff")
    sa = json.dumps(a, indent=1, ensure_ascii=False, sort_keys=True).splitlines() if a else ["(missing)"]
    sb = json.dumps(b, indent=1, ensure_ascii=False, sort_keys=True).splitlines() if b else ["(missing)"]
    print("\n".join(list(difflib.unified_diff(sa, sb, la, lb, lineterm="", n=1))[:150]))
    print("```\n</details>\n")
