#!/usr/bin/env python3
# Boundary values for every option of every nvme command, from
# "nvme utils dump-command-metadata". Runs the commands against an nvme-loop
# namespace. Usage: nvme-args.py <metadata.json> <shard> <shards>
# env: NVME, DNVME, OUT, ARGS_BUDGET (seconds per shard)

import glob
import json
import os
import subprocess
import sys
import time
import zlib

meta = json.load(open(sys.argv[1]))
shard, shards = int(sys.argv[2]), int(sys.argv[3])
NVME = os.environ["NVME"]
DNVME = os.environ["DNVME"]
OUT = os.environ["OUT"]
BUDGET = int(os.environ.get("ARGS_BUDGET", "2700"))
TMO = 15
SCRATCH = "/var/tmp/nvme-args"
os.makedirs(SCRATCH, exist_ok=True)
os.makedirs(os.path.join(OUT, "cmd"), exist_ok=True)

LONG = "A" * 4100
VALUES = {
    "int": ["-1", "0", "1", "2147483647", "2147483648", "-2147483649", "abc", ""],
    "u8": ["0", "255", "256", "-1", "0x100"],
    "u16": ["0", "65535", "65536", "-1"],
    "u32": ["0", "1", "4294967295", "4294967296", "-1"],
    "u64": ["0", "18446744073709551615", "18446744073709551616", "-1"],
    "size": ["0", "1", "4096", "1k", "16E", "18446744073709551615", "-1", "1z"],
    "double": ["nan", "inf", "-1", "1e308"],
    "string": ["", LONG, "%n%s%x", ",,,"],
    "file": ["/dev/null", SCRATCH + "/out.bin", "/nonexistent/dir/x", "A" * 5000],
    "directory": [SCRATCH, "/nonexistent", ""],
}
# never return, or take the machine down
SKIP = {"top", "monitor", "discoverd", "wait", "keysd"}
LONG_RUNNING = {"connect", "connect-all", "discover", "dim"}

start = time.time()
n = 0
cases = 0


def devs():
    ns = sorted(glob.glob("/dev/nvme[0-9]*n1"))
    if not ns:
        subprocess.run([DNVME, "connect", "-t", "loop", "-n",
                        "nqn.2026-12.io.osslab:args", "--nr-io-queues=1"],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        subprocess.run(["udevadm", "settle", "-t", "10"])
        ns = sorted(glob.glob("/dev/nvme[0-9]*n1"))
    if not ns:
        return "/dev/nvme0n1", "/dev/nvme0"
    return ns[0], ns[0].rsplit("n", 1)[0]


def run(tag, argv):
    global n
    n += 1
    base = os.path.join(OUT, "cmd", "a%06d" % n)
    with open(base + ".args", "w") as f:
        f.write(json.dumps(argv) + "\n")
    t0 = time.time()
    try:
        with open(base + ".out", "wb") as o, open(base + ".err", "wb") as e:
            p = subprocess.run([NVME] + argv, stdout=o, stderr=e,
                               stdin=subprocess.DEVNULL, timeout=TMO)
        rc = p.returncode
    except subprocess.TimeoutExpired:
        rc = 124
    dt = time.time() - t0
    # keep only interesting outputs: crashes, timeouts and json
    if rc in (0, 1, 2, 22) and "-o" not in argv and os.path.getsize(base + ".err") < 4096:
        os.unlink(base + ".out")
    if rc < 0:
        rc = 128 - rc
    with open(os.path.join(OUT, "runs.tsv"), "a") as f:
        f.write("%s\t%s\t%d\t%.3f\t-\t%s\n" % ("a%06d" % n, tag, rc, dt,
                                              json.dumps(argv)))


def cmd_list():
    for c in meta.get("commands", []):
        yield None, c
    for p in meta.get("plugins", []):
        for c in p.get("commands", []):
            yield p["name"], c


for plugin, c in cmd_list():
    name = c["name"]
    key = (plugin or "") + "/" + name
    if zlib.crc32(key.encode()) % shards != shard:
        continue
    if name in SKIP:
        continue
    if time.time() - start > BUDGET:
        print("budget reached", file=sys.stderr)
        break
    pre = [plugin, name] if plugin else [name]
    needs_dev = c.get("device", "required") != "none"
    ns, ctrl = devs()
    vendor = plugin is not None and not plugin.startswith("cmds")
    dvals = [ns] if needs_dev else []
    run(key + " base", pre + dvals)
    if needs_dev:
        run(key + " ctrl", pre + [ctrl])
        for bad in ["", "/dev/null", "nvme999n1", "/dev/" + "n" * 300, "-"]:
            run(key + " baddev", pre + [bad])
    for o in c.get("options", []):
        if o.get("hidden") or o.get("global"):
            continue
        t = o.get("type", "string")
        if t in ("flag", "count"):
            vals = [None]
        elif t in ("enum",):
            vals = list(o.get("values", [])) + ["bogus", ""]
        elif t == "enum-list":
            v = o.get("values", [])
            vals = [",".join(v), "bogus,", ","]
        else:
            vals = list(VALUES.get(t, VALUES["string"]))
            r = o.get("range")
            if r:
                vals += [str(r["min"] - 1), str(r["max"] + 1), str(r["max"])]
        if vendor:
            vals = vals[:3]
        if name in LONG_RUNNING:
            vals = vals[:2]
        for v in vals:
            ns, ctrl = devs()
            dv = [ns] if needs_dev else []
            arg = ["--" + o["long"]] if v is None else ["--" + o["long"] + "=" + v]
            run("%s --%s" % (key, o["long"]), pre + dv + arg)
            cases += 1
    # json output of the base command, once
    if needs_dev:
        ns, ctrl = devs()
        run(key + " json", pre + [ns, "-o", "json"])

print("shard %d/%d: %d runs, %.0f s" % (shard, shards, n, time.time() - start))
