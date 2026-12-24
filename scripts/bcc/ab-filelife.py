#!/usr/bin/env python3
"""Summarise ab-filelife.sh outputs: which of the known files each build reported, with which age/action."""
import glob, os, re, sys

out = sys.argv[1]
labels = sorted({os.path.basename(p).split(".")[0] for p in glob.glob(os.path.join(out, "*.out"))})
rounds = sorted({int(os.path.basename(p).split(".")[1]) for p in glob.glob(os.path.join(out, "*.out"))})

# expected: (key, what the truth says, filelife expectation, filegone expectation)
EXP = [
    ("life-a-500ms", "created, deleted after 0.5 s"),
    ("life-b-1500ms", "created, deleted after 1.5 s"),
    ("life-c-0ms", "created, deleted at once"),
    ("life-d-mknod-300ms", "mknod(S_IFREG), deleted after 0.3 s"),
    ("life-e-old", "renamed to life-e-new"),
    ("life-e-new", "deleted (after the rename)"),
    ("life-f-dir", "mkdir, rmdir"),
    ("life-g-missing", "unlink fails with ENOENT"),
]


def parse(label, r):
    lines = open(os.path.join(out, "%s.%d.out" % (label, r)), errors="replace").read().splitlines()
    ev = {}
    other = []
    for ln in lines:
        if not ln.strip() or ln.startswith(("TIME", "Tracing", "Hit Ctrl", "Detaching")):
            continue
        hit = False
        for key, _ in EXP:
            if key in ln:
                hit = True
                toks = ln.split()
                desc = ""
                if "filegone" in label:
                    m = re.search(r"\b(DELETE|RENAME)\b(.*)$", ln)
                    desc = (m.group(1) + m.group(2)).strip() if m else ln.strip()
                else:
                    # ... AGE(s) FILE
                    for i, t in enumerate(toks):
                        if key in t and i > 0:
                            desc = toks[i - 1] + " s"
                ev.setdefault(key, []).append(desc)
        if not hit:
            other.append(ln.strip())
    return ev, other, len(lines)


print("| expected | " + " | ".join(labels) + " |")
print("|---|" + "---|" * len(labels))
res = {(l, r): parse(l, r) for l in labels for r in rounds}
for key, what in EXP:
    cells = []
    for l in labels:
        seen = [res[(l, r)][0].get(key) for r in rounds]
        n = sum(1 for s in seen if s)
        descs = sorted({d for s in seen if s for d in s})
        cells.append("%d/%d %s" % (n, len(rounds), ", ".join(descs)[:60]) if n else "0/%d" % len(rounds))
    print("| `%s` %s | %s |" % (key, what, " | ".join(cells)))
cells = []
for l in labels:
    o = [x for r in rounds for x in res[(l, r)][1]]
    cells.append("%d" % len(o))
print("| other lines (not one of the files above) | %s |" % " | ".join(cells))
print()
for l in labels:
    o = [x for r in rounds for x in res[(l, r)][1]]
    if o:
        print("%s, first other lines:" % l)
        print("```")
        for x in o[:6]:
            print(x[:160])
        print("```")
    for r in rounds:
        err = os.path.join(out, "%s.%d.err" % (l, r))
        e = [x for x in open(err, errors="replace").read().splitlines() if x.strip() and not x.startswith("libbpf:")]
        if e:
            print("%s round %d stderr: `%s`" % (l, r, e[0][:160]))
