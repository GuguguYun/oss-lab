#!/usr/bin/env python3
"""Replay libFuzzer crash files and group them by the top project frame.

usage: triage.py OUTDIR TARGET=BINARY:CRASHDIR...

Writes OUTDIR/<n>-<target>.txt (full sanitizer report per unique crash) and
prints a markdown table for the job summary.
"""
import os
import re
import subprocess
import sys

PROJECT_DIRS = ("/auparse/", "/lib/", "/common/", "/src/", "/tools/",
                "/audisp/", "/fuzz/")
SKIP = ("compiler-rt", "sanitizer", "/libc", "glibc", "/usr/include",
        "libFuzzer", "FuzzerLoop", "FuzzerDriver")

FRAME = re.compile(r"^\s*#(\d+) 0x[0-9a-f]+ in (\S+) (\S+?)(?::(\d+))?(?::\d+)?$")


def parse(report):
    """Return (kind, frames, location) for a sanitizer report text."""
    kind = None
    loc = None
    m = re.search(r"ERROR: (AddressSanitizer|LeakSanitizer|libFuzzer|MemorySanitizer): ([\w-]+)(?: on [^\n]*)?", report)
    if m:
        kind = "%s %s" % (m.group(1).replace("Sanitizer", "San"), m.group(2))
    m2 = re.search(r"^(\S+?):(\d+):\d+: runtime error: ([^\n]*)", report, re.M)
    if m2 and (kind is None or "deadly" in kind):
        msg = re.sub(r"0x[0-9a-f]+|-?\d+", "N", m2.group(3))[:80]
        kind = "UBSan: " + msg
        loc = "%s:%s" % (os.path.basename(m2.group(1)), m2.group(2))
    if m and "READ" in report.split(m.group(0))[1][:200]:
        kind += " READ"
    elif m and "WRITE" in report.split(m.group(0))[1][:200]:
        kind += " WRITE"
    frames = []
    for line in report.splitlines():
        f = FRAME.match(line)
        if not f:
            if frames and line.strip() == "":
                break
            continue
        func, path, lno = f.group(2), f.group(3), f.group(4)
        if any(s in path for s in SKIP):
            continue
        if any(d in path for d in PROJECT_DIRS):
            frames.append("%s %s:%s" % (func, os.path.basename(path), lno or "?"))
        if len(frames) >= 3:
            break
    if kind is None:
        if "Segmentation fault" in report or "SEGV" in report:
            kind = "SEGV"
        elif "timeout" in report:
            kind = "timeout"
        else:
            kind = "unknown"
    if loc is None:
        loc = frames[0].split(" ", 1)[1] if frames else "?"
    return kind, frames, loc


def key_of(kind, frames, loc):
    top = frames[0] if frames else loc
    return "%s @ %s" % (kind, top)


def main():
    outdir = sys.argv[1]
    os.makedirs(outdir, exist_ok=True)
    groups = {}
    env = dict(os.environ)
    env.setdefault("ASAN_OPTIONS", "symbolize=1:detect_leaks=1")
    env.setdefault("UBSAN_OPTIONS", "print_stacktrace=1:halt_on_error=1")
    for spec in sys.argv[2:]:
        target, rest = spec.split("=", 1)
        binary, cdir = rest.split(":", 1)
        if not os.path.isdir(cdir):
            continue
        for name in sorted(os.listdir(cdir)):
            if not re.match(r"(crash|leak|timeout|oom|slow-unit)-", name):
                continue
            path = os.path.join(cdir, name)
            try:
                p = subprocess.run([binary, "-runs=1", "-timeout=25", path],
                                   capture_output=True, text=True,
                                   errors="replace", env=env, timeout=120)
                rep = p.stderr
            except subprocess.TimeoutExpired:
                rep = "ERROR: libFuzzer: timeout (replay took >120s)"
            kind, frames, loc = parse(rep)
            if kind == "unknown" and name.startswith("timeout"):
                kind = "libFuzzer timeout"
            k = key_of(kind, frames, loc)
            g = groups.setdefault(k, {"n": 0, "targets": set(), "ex": path,
                                      "frames": frames, "rep": rep,
                                      "size": os.path.getsize(path)})
            g["n"] += 1
            g["targets"].add(target)
            if os.path.getsize(path) < g["size"]:
                g.update(ex=path, rep=rep, size=os.path.getsize(path))
    print("| # | kind @ top frame | next frames | count | targets | smallest input |")
    print("|---|---|---|---|---|---|")
    for i, (k, g) in enumerate(sorted(groups.items(), key=lambda x: -x[1]["n"]), 1):
        with open(os.path.join(outdir, "%02d.txt" % i), "w") as f:
            f.write("key: %s\ninput: %s\n\n%s" % (k, g["ex"], g["rep"]))
        print("| %d | `%s` | %s | %d | %s | %s (%d B) |" % (
            i, k.replace("|", "/"), "<br>".join(g["frames"][1:]) or "-", g["n"],
            ",".join(sorted(g["targets"])), os.path.basename(g["ex"]), g["size"]))
    if not groups:
        print("| - | no crashes | - | 0 | - | - |")


if __name__ == "__main__":
    main()
