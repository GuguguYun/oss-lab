#!/usr/bin/env python3
"""Measure import / CLI start-up cost of an installed package.

usage: startup.py LABEL PYTHON OUT_JSON -- STMT [STMT ...] [--cli CMD ...]

For every Python statement STMT (run as `PYTHON -c STMT`) and every CLI
command (a shell string) it records, on the same runner, interleaved:
  - wall time of 21 runs (median / min / p90) after 2 warm-up runs,
  - number of modules in sys.modules and max RSS after the statement,
  - `-X importtime` breakdown: self time summed per top-level package and the
    slowest modules by cumulative time.
Prints a Markdown report (for the job summary) and writes OUT_JSON.
"""
import json
import os
import re
import shlex
import statistics
import subprocess
import sys
import time

RUNS = int(os.environ.get("RUNS", "21"))


def run_wall(argv, env=None):
    t0 = time.perf_counter()
    p = subprocess.run(argv, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env)
    return time.perf_counter() - t0, p.returncode


def importtime(py, stmt):
    p = subprocess.run([py, "-X", "importtime", "-c", stmt], capture_output=True, text=True)
    per_pkg = {}
    mods = []
    for line in p.stderr.splitlines():
        m = re.match(r"import time:\s+(\d+) \|\s+(\d+) \| (\s*)(\S+)", line)
        if not m:
            continue
        self_us, cum_us, indent, name = int(m[1]), int(m[2]), len(m[3]), m[4]
        top = name.split(".")[0]
        per_pkg[top] = per_pkg.get(top, 0) + self_us
        mods.append((cum_us, indent // 2, name))
    mods.sort(reverse=True)
    return per_pkg, mods


def main():
    label, py, out = sys.argv[1], sys.argv[2], sys.argv[3]
    rest = sys.argv[5:]
    stmts, clis = [], []
    target = stmts
    for a in rest:
        if a == "--cli":
            target = clis
            continue
        target.append(a)

    cases = [("py", s, [py, "-c", s]) for s in stmts] + [("cli", c, ["bash", "-c", c]) for c in clis]
    for _ in range(2):
        for _, _, argv in cases:
            run_wall(argv)
    times = {c[1]: [] for c in cases}
    rcs = {}
    for _ in range(RUNS):
        for _, key, argv in cases:
            dt, rc = run_wall(argv)
            times[key].append(dt)
            rcs[key] = rc

    result = {"label": label, "python": py, "cases": []}
    print(f"## {label}: start-up\n")
    print(f"{RUNS} interleaved runs per row after 2 warm-up runs; times in ms.\n")
    print("| what | median | min | p90 | modules | max RSS MB | exit |")
    print("|---|---|---|---|---|---|---|")
    for kind, key, argv in cases:
        ts = sorted(times[key])
        med, mn, p90 = statistics.median(ts) * 1000, ts[0] * 1000, ts[int(0.9 * (len(ts) - 1))] * 1000
        nmods = rss = None
        if kind == "py":
            probe = key + "\nimport sys, resource\nprint(len(sys.modules), resource.getrusage(resource.RUSAGE_SELF).ru_maxrss)"
            p = subprocess.run([py, "-c", probe], capture_output=True, text=True)
            try:
                a, b = p.stdout.split()[-2:]
                nmods, rss = int(a), int(b) / 1024
            except Exception:
                pass
        row = {"kind": kind, "what": key, "median_ms": med, "min_ms": mn, "p90_ms": p90,
               "modules": nmods, "rss_mb": rss, "exit": rcs[key], "all_ms": [t * 1000 for t in times[key]]}
        result["cases"].append(row)
        print(f"| `{key}` | {med:.0f} | {mn:.0f} | {p90:.0f} | {nmods if nmods is not None else '-'} | "
              f"{rss:.0f} | {rcs[key]} |" if rss is not None else
              f"| `{key}` | {med:.0f} | {mn:.0f} | {p90:.0f} | - | - | {rcs[key]} |")
    print()

    for kind, key, argv in cases:
        if kind != "py":
            continue
        per_pkg, mods = importtime(py, key)
        total = sum(per_pkg.values())
        top_pkgs = sorted(per_pkg.items(), key=lambda kv: -kv[1])[:20]
        print(f"### `-X importtime` for `{key}` (sum of self time {total/1000:.0f} ms)\n")
        print("| top-level package | self ms | share |")
        print("|---|---|---|")
        for name, us in top_pkgs:
            print(f"| {name} | {us/1000:.1f} | {100*us/max(total,1):.0f}% |")
        print()
        print("<details><summary>slowest modules by cumulative time</summary>\n")
        print("| cumulative ms | depth | module |")
        print("|---|---|---|")
        for cum, depth, name in mods[:40]:
            print(f"| {cum/1000:.1f} | {depth} | {name} |")
        print("\n</details>\n")
        for row in result["cases"]:
            if row["what"] == key:
                row["importtime_total_ms"] = total / 1000
                row["importtime_pkgs"] = [(n, us / 1000) for n, us in sorted(per_pkg.items(), key=lambda kv: -kv[1])]
                row["importtime_mods"] = [(c / 1000, d, n) for c, d, n in mods[:200]]

    with open(out, "w") as f:
        json.dump(result, f, indent=1)


if __name__ == "__main__":
    main()
