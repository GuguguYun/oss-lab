#!/usr/bin/env python3
"""af_unix plugin client for the daemon tests.

usage: daemon-afclient.py <mode> <socket> <seconds> <outfile>

modes: reader | slow | none | reconnect
In string output each line should be one record starting with "type=";
lines that do not are counted as broken. Writes one summary line:
  connects=N bytes=N lines=N broken=N first_broken=<repr>
"""
import socket
import sys
import time

mode, path, secs, out = sys.argv[1], sys.argv[2], float(sys.argv[3]), sys.argv[4]
end = time.time() + secs
stats = {"connects": 0, "refused": 0, "bytes": 0, "lines": 0, "broken": 0}
first_broken = ""


def connect():
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        s.connect(path)
    except OSError:
        stats["refused"] += 1
        s.close()
        return None
    stats["connects"] += 1
    return s


def consume(buf, data):
    """split complete lines, count broken ones, return the remainder"""
    global first_broken
    buf += data
    *lines, rest = buf.split(b"\n")
    for ln in lines:
        stats["lines"] += 1
        if not ln.startswith(b"type="):
            stats["broken"] += 1
            if not first_broken:
                first_broken = repr(ln[:120])
    return rest


s = None
buf = b""
while time.time() < end:
    if s is None:
        s = connect()
        buf = b""
        if s is None:
            time.sleep(0.05)
            continue
    if mode == "none":
        time.sleep(0.5)
        continue
    if mode == "reconnect":
        # read for 20 ms, then drop the connection
        s.settimeout(0.02)
        stop = time.time() + 0.02
        try:
            while time.time() < stop:
                d = s.recv(65536)
                if not d:
                    break
                stats["bytes"] += len(d)
                buf = consume(buf, d)
        except socket.timeout:
            pass
        s.close()
        s = None
        continue
    s.settimeout(0.5)
    try:
        d = s.recv(4096 if mode == "slow" else 65536)
    except socket.timeout:
        continue
    if not d:
        s.close()
        s = None
        continue
    stats["bytes"] += len(d)
    buf = consume(buf, d)
    if mode == "slow":
        time.sleep(0.1)

with open(out, "w") as f:
    f.write(" ".join("%s=%d" % kv for kv in stats.items()))
    f.write(" first_broken=%s\n" % first_broken)
