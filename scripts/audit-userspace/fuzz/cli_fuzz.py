#!/usr/bin/env python3
"""Mutate audit logs and feed them to ASan/UBSan builds of ausearch,
aureport and aulast with many option combinations.

usage: cli_fuzz.py BINDIR SEEDDIR SECONDS OUTDIR [JOBS]

Prints a markdown summary; each unique crash (grouped like triage.py) is
saved under OUTDIR/<n>/ with the input, the command line and the report.
"""
import concurrent.futures as cf
import os
import random
import shlex
import subprocess
import sys
import tempfile
import threading
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from triage import parse, key_of  # noqa: E402

bindir, seeddir, seconds, outdir = (os.path.abspath(sys.argv[1]), sys.argv[2],
                                    int(sys.argv[3]), os.path.abspath(sys.argv[4]))
jobs = int(sys.argv[5]) if len(sys.argv) > 5 else os.cpu_count() or 2
os.makedirs(outdir, exist_ok=True)

seeds = []
for root, _, files in os.walk(seeddir):
    for f in files:
        p = os.path.join(root, f)
        if os.path.getsize(p) <= 1 << 20:
            seeds.append(open(p, "rb").read())
if not seeds:
    sys.exit("no seeds")

VALUES = [b"", b"\"", b"'", b"(", b")", b"=", b"0x", b"-1", b"4294967295",
          b"18446744073709551615", b"99999999999999999999999", b"-2147483648",
          b"%n%s%x", b"\x1d", b"\x00", b"\xff\xfe", b"(null)", b"?",
          b"\"" + b"A" * 300 + b"\"", b"\\", b"\t", b"\r",
          b"0" * 3, b"F" * 7, b"ZZ", b"00" * 64]
TIMESTAMPS = [b"msg=audit(", b"msg=audit()", b"msg=audit(1:)", b"msg=audit(.:)",
              b"msg=audit(99999999999999999999.999:1)",
              b"msg=audit(1700000000.1234567:1)", b"msg=audit(-1.-1:-1)",
              b"msg=audit(1700000000.000:18446744073709551616)",
              b"msg=audit(1700000000.000:1700000000.000:1)",
              b"msg=audit(1700000000.000:1", b"msg=audit(1700000000:5)"]
LONG = [1000, 4095, 4096, 4097, 8191, 8192, 8193, 16384, 65535, 65536, 70000, 200000]


def long_value(r):
    n = r.choice(LONG)
    kind = r.randrange(4)
    if kind == 0:
        return b"A" * n
    if kind == 1:
        return b"41" * (n // 2) + (b"4" if r.random() < 0.5 else b"")
    if kind == 2:
        return b"\"" + b"/x" * (n // 2) + b"\""
    return b"'" + b"a=b " * (n // 4) + b"'"


def mutate(r):
    data = r.choice(seeds)
    if r.random() < 0.3:
        data += r.choice(seeds)
    lines = data.split(b"\n")
    for _ in range(r.randint(1, 8)):
        if not lines:
            lines = [b""]
        i = r.randrange(len(lines))
        ln = lines[i]
        op = r.randrange(16)
        if op == 0 and ln:
            j = r.randrange(len(ln))
            ln = ln[:j] + bytes([r.randrange(256)]) + ln[j + 1:]
        elif op == 1 and ln:
            ln = ln[:r.randrange(len(ln))]
        elif op == 2:
            lines[i:i] = [ln] * r.choice([2, 10, 100, 600, 3000])
            continue
        elif op in (3, 4, 5):
            # replace a value after '='
            eqs = [k for k, c in enumerate(ln) if c == 0x3d]
            if eqs:
                j = r.choice(eqs) + 1
                end = ln.find(b" ", j)
                end = len(ln) if end < 0 else end
                v = long_value(r) if op == 5 else r.choice(VALUES)
                ln = ln[:j] + v + ln[end:]
        elif op == 6 and ln:
            for ch in (b"=", b"\"", b"'", b" ", b")", b":", b"(", b"."):
                if ch in ln and r.random() < 0.3:
                    k = r.choice([k for k in range(len(ln)) if ln[k:k + 1] == ch])
                    ln = ln[:k] + ln[k + 1:]
        elif op == 7:
            r.shuffle(lines)
            continue
        elif op == 8 and ln:
            j = r.randrange(len(ln) + 1)
            ln = ln[:j] + r.choice([b"\x00", b"\x1d", b"\n", b"\r", b"\x1dA=B"]) + ln[j:]
        elif op == 9 and b"msg=audit(" in ln:
            j = ln.find(b"msg=audit(")
            k = ln.find(b"): ", j)
            k = len(ln) if k < 0 else k
            ln = ln[:j] + r.choice(TIMESTAMPS) + ln[k:]
        elif op == 10:
            other = r.choice(seeds).split(b" ")
            ln = ln + b" " + b" ".join(r.sample(other, min(len(other), r.randint(1, 5))))
        elif op == 11:
            ln = r.choice([b"node=" + b"N" * r.choice(LONG) + b" ", b"node= ", b"node="]) + ln
        elif op == 12:
            ln = ln.replace(b"type=", r.choice([b"type=UNKNOWN[", b"type=99999 ", b"type=", b"type=EOE ", b"type=PROCTITLE "]), 1)
        elif op == 13 and ln:
            j = r.randrange(len(ln))
            ln = ln[:j] + ln[j + r.randint(1, 40):]
        elif op == 14:
            ln = ln + b" " + b" ".join(b"f%d=%d" % (k, k) for k in range(r.choice([100, 1000, 5000])))
        else:
            ln = ln.replace(b"proctitle=", b"proctitle=" + r.choice([b"0", b"00", b"G0", b"(null)", b"\"x\x00y\""]), 1)
        lines[i] = ln
    out = b"\n".join(lines)
    if r.random() < 0.1:
        out = out.rstrip(b"\n")
    return out


AUSEARCH_OPTS = [["-i"], ["--format", "raw"], ["--format", "default"], ["--format", "interpret"],
                 ["--format", "csv"], ["--format", "text"], ["-m", "ALL"], ["-m", "SYSCALL,PATH"],
                 ["-m", "USER_LOGIN"], ["-m", "AVC"], ["--extra-labels"], ["--extra-keys"],
                 ["--extra-obj2"], ["--extra-time"], ["-sv", "yes"], ["-sv", "no"], ["-k", "watch"],
                 ["-ua", "0"], ["-ui", "1000"], ["-x", "/usr/bin/cat"], ["-f", "/etc/shadow"],
                 ["-hn", "10.0.0.1"], ["-se", "unconfined"], ["-su", "unconfined"], ["-o", "x"],
                 ["--session", "1"], ["-a", "1001"], ["-p", "1"], ["-pp", "1"], ["-c", "cat"],
                 ["-sc", "open"], ["-tm", "pts0"], ["-w"], ["--escape", "raw"], ["--escape", "shell"],
                 ["--escape", "shell_quote"], ["-l"], ["--just-one"], ["-r"], ["-e", "3"],
                 ["-n", "alpha"], ["-gi", "0"], ["--uuid", "x"], ["-vm", "guest"], ["-ge", "0"],
                 ["-ue", "0"], ["-ul", "1000"], ["--arch", "b64"], ["--exit", "-13"],
                 ["-ts", "01/01/2000"], ["-te", "now"]]
AUREPORT_OPTS = [["-au"], ["-a"], ["-c"], ["-cr"], ["-e"], ["-f"], ["-h"], ["-k"], ["-l"],
                 ["-m"], ["-ma"], ["-n"], ["-p"], ["-r"], ["-s"], ["-sc"], ["-t"], ["-tm"],
                 ["-u"], ["-x"], ["--comm"], ["--virt"], ["--integrity"], ["--mods"],
                 ["--config"], ["--crypto"], ["--anomaly"], ["--response"], ["--avc"],
                 ["--mac"], ["--tty"], ["--login"], ["--log"], ["--key"], ["--event"]]
AUREPORT_MODS = [["-i"], ["--summary"], ["--failed"], ["--success"], ["--escape", "raw"],
                 ["--node", "alpha"], ["-ts", "01/01/2000"], ["-te", "now"]]
AULAST_OPTS = [["--bad"], ["--proof"], ["--extract"], ["--user", "u1"], ["--tty", "ssh"],
               ["--debug"], ["--user", "root"], ["--tty", "pts/0"]]


def command(r, path):
    tool = r.choices(["ausearch", "aureport", "aulast", "aulast-stdin"], [5, 4, 2, 1])[0]
    if tool == "ausearch":
        opts = sum(r.sample(AUSEARCH_OPTS, r.randint(0, 4)), [])
        return tool, [os.path.join(bindir, "ausearch"), "-if", path] + opts, None
    if tool == "aureport":
        opts = sum(r.sample(AUREPORT_OPTS, r.randint(1, 2)) +
                   r.sample(AUREPORT_MODS, r.randint(0, 2)), [])
        return tool, [os.path.join(bindir, "aureport"), "-if", path] + opts, None
    opts = sum(r.sample(AULAST_OPTS, r.randint(0, 3)), [])
    if tool == "aulast":
        return tool, [os.path.join(bindir, "aulast"), "-f", path] + opts, None
    return tool, [os.path.join(bindir, "aulast"), "--stdin"] + opts, path


env = dict(os.environ)
env["ASAN_OPTIONS"] = "detect_leaks=0:exitcode=86:abort_on_error=0:symbolize=1:allocator_may_return_null=1:handle_abort=1"
env["UBSAN_OPTIONS"] = "halt_on_error=1:print_stacktrace=1:exitcode=87"
env["TZ"] = "UTC"
env["LC_ALL"] = "C"

lock = threading.Lock()
stats = {}
groups = {}
hangs = []
deadline = time.time() + seconds


def worker(wid):
    r = random.Random(wid * 7919 + int(time.time()))
    wd = tempfile.mkdtemp(prefix="clifuzz%d." % wid)
    path = os.path.join(wd, "in.log")
    while time.time() < deadline:
        data = mutate(r)
        with open(path, "wb") as f:
            f.write(data)
        tool, argv, stdin_path = command(r, path)
        t0 = time.time()
        try:
            with open(stdin_path or os.devnull, "rb") as sin:
                p = subprocess.run(argv, stdin=sin, stdout=subprocess.DEVNULL,
                                   stderr=subprocess.PIPE, env=env, cwd=wd, timeout=30)
            rc, err = p.returncode, p.stderr.decode("latin-1")
        except subprocess.TimeoutExpired:
            rc, err = None, ""
        dt = time.time() - t0
        with lock:
            s = stats.setdefault(tool, [0, 0, 0.0])
            s[0] += 1
            s[2] = max(s[2], dt)
        if rc is None:
            with lock:
                if len(hangs) < 20:
                    d = os.path.join(outdir, "hang-%02d" % len(hangs))
                    os.makedirs(d, exist_ok=True)
                    open(os.path.join(d, "input.log"), "wb").write(data)
                    open(os.path.join(d, "cmd.txt"), "w").write(shlex.join(argv) + "\n")
                    hangs.append((tool, len(data)))
            continue
        crashed = rc in (86, 87) or rc < 0 or "ERROR: AddressSanitizer" in err or "runtime error:" in err
        if not crashed:
            continue
        kind, frames, loc = parse(err)
        if rc < 0 and kind == "unknown":
            kind = "signal %d" % -rc
        k = "%s: %s" % (tool.replace("-stdin", ""), key_of(kind, frames, loc))
        with lock:
            stats[tool][1] += 1
            g = groups.get(k)
            if g is None or len(data) < g["size"]:
                n = g["n"] if g else 0
                idx = g["idx"] if g else len(groups) + 1
                d = os.path.join(outdir, "%02d" % idx)
                os.makedirs(d, exist_ok=True)
                open(os.path.join(d, "input.log"), "wb").write(data)
                cmd = shlex.join([a.replace(path, "input.log") for a in argv])
                if stdin_path:
                    cmd += " < input.log"
                open(os.path.join(d, "cmd.txt"), "w").write(cmd + "\n")
                open(os.path.join(d, "report.txt"), "w").write(err)
                groups[k] = {"n": n, "idx": idx, "size": len(data), "cmd": cmd, "frames": frames}
            groups[k]["n"] += 1


with cf.ThreadPoolExecutor(jobs) as ex:
    list(ex.map(worker, range(jobs)))

print("| tool | runs | crashing runs | slowest run (s) |")
print("|---|---|---|---|")
for tool, (runs, crashes, slow) in sorted(stats.items()):
    print("| %s | %d | %d | %.1f |" % (tool, runs, crashes, slow))
print()
print("| # | tool: kind @ top frame | next frames | count | smallest input | command |")
print("|---|---|---|---|---|---|")
for k, g in sorted(groups.items(), key=lambda x: x[1]["idx"]):
    print("| %02d | `%s` | %s | %d | %d B | `%s` |" % (
        g["idx"], k.replace("|", "/"), "<br>".join(g["frames"][1:]) or "-",
        g["n"], g["size"], g["cmd"].replace("|", "/")))
if not groups:
    print("| - | no crashes | - | 0 | - | - |")
print()
print("hangs (>30 s): %d" % len(hangs))
