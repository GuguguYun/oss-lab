#!/usr/bin/env python3
"""Read `bpftool prog show -j` on stdin; print run_cnt and recursion_misses of
programs owned by the given comm, or (bootstrap bpftool has no "pids") whose
name starts with the given prefix."""
import json, sys
comm, prefix = sys.argv[1], sys.argv[2]
out = []
for p in json.load(sys.stdin):
    owned = any(x.get("comm") == comm for x in p.get("pids", []))
    if owned or p.get("name", "").startswith(prefix):
        out.append("%s run_cnt=%s misses=%s" % (p.get("name"), p.get("run_cnt", "?"), p.get("recursion_misses", 0)))
print("; ".join(out))
