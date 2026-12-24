#!/bin/bash
# SysV shared memory above 4GiB: native ipcs / /proc vs PCP's ipc.shm.*
# metrics, pcp ipcs and pcp atop, on the same runner.  Output in $1.
set -u
out=${1:-out}
mkdir -p "$out"

# three segments: 16GiB (never touched), 5GiB (4.25GiB touched, so the
# resident total is above 4GiB) and 4KiB; SHM_NORESERVE so the 16GiB one
# needs no memory or swap accounting
python3 - "$out" <<'PY' &
import ctypes, ctypes.util, os, sys, time
out = sys.argv[1]
libc = ctypes.CDLL(ctypes.util.find_library("c"), use_errno=True)
libc.shmget.restype = ctypes.c_int
libc.shmget.argtypes = [ctypes.c_int, ctypes.c_size_t, ctypes.c_int]
libc.shmat.restype = ctypes.c_void_p
libc.shmat.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_int]
IPC_CREAT, SHM_NORESERVE = 0o1000, 0o10000
ids = []
for key, size, flags in [(0x5ca1ab1e, 16 << 30, SHM_NORESERVE),
                         (0x5ca1ab1f, 5 << 30, SHM_NORESERVE),
                         (0x5ca1ab20, 4096, 0)]:
    i = libc.shmget(key, size, IPC_CREAT | 0o600 | flags)
    if i < 0:
        print("shmget(%d): %s" % (size, os.strerror(ctypes.get_errno())), flush=True)
    ids.append(i)
addr = libc.shmat(ids[1], None, 0)
chunk = 256 << 20
for n in range(17):                     # 17 x 256MiB = 4.25GiB
    ctypes.memset(addr + n * chunk, 1, chunk)
open(out + "/.ready", "w").close()
time.sleep(900)
PY
for i in $(seq 1 120); do [ -e "$out/.ready" ] && break; sleep 1; done
sleep 2

{
  echo "## kernel $(uname -r) $(uname -m), pagesize $(getconf PAGESIZE)"
  pminfo -f pmcd.version | sed -n 's/^ *value/pcp version/p'
} > "$out/env.txt"

cat /proc/sysvipc/shm > "$out/proc_sysvipc_shm.txt"
grep -E '^(Shmem|MemTotal|MemFree):' /proc/meminfo > "$out/proc_meminfo.txt"
ipcs -m > "$out/native-ipcs-m.txt" 2>&1
ipcs -m -u > "$out/native-ipcs-u.txt" 2>&1
ipcs -m -l > "$out/native-ipcs-l.txt" 2>&1
ipcs -m -b > "$out/native-ipcs-b.txt" 2>&1
pminfo -f ipc.shm > "$out/pminfo-ipc-shm.txt" 2>&1
pminfo -d ipc.shm.tot ipc.shm.rss ipc.shm.swp ipc.shm.segsz ipc.shm.max_segsz ipc.shm.max_shmsys > "$out/pminfo-d.txt" 2>&1
pcp ipcs -u > "$out/pcp-ipcs-u.txt" 2>&1
pcp ipcs -l > "$out/pcp-ipcs-l.txt" 2>&1
timeout 60 pcp atop -P MEM 1 1 > "$out/pcp-atop-MEM.txt" 2>&1
TERM=dumb COLUMNS=200 LINES=60 timeout 60 pcp atop 1 1 < /dev/null > "$out/pcp-atop-screen.txt" 2>&1
grep -E "^MEM|shrss|shswp" "$out/pcp-atop-screen.txt" | head -6 > "$out/pcp-atop-shm.txt"

# what an archive keeps: 3 seconds of pmlogger, then pmdumplog
cat > "$out/pmlogger.conf" <<'CONF'
log mandatory on every 1 sec { ipc.shm.tot ipc.shm.rss ipc.shm.segsz ipc.shm.max_segsz }
CONF
timeout 20 pmlogger -c "$out/pmlogger.conf" -s 3 "$out/arch" > "$out/pmlogger.log" 2>&1
pmdumplog "$out/arch" ipc.shm.tot ipc.shm.rss ipc.shm.segsz ipc.shm.max_segsz 2>&1 | tail -12 > "$out/pmdumplog.txt"

# the archive upstream ships with its QA suite
za=$(ls /var/lib/pcp/testsuite/archives/pcp-zeroconf.meta* 2>/dev/null | head -1)
if [ -n "$za" ]; then
  za=${za%.meta*}
  { pminfo -d -a "$za" ipc.shm.max_segsz ipc.shm.max_shmsys; pmval -a "$za" -s 1 ipc.shm.max_segsz; pmval -a "$za" -s 1 ipc.shm.max_shmsys; } > "$out/zeroconf-archive.txt" 2>&1
fi

# digest: segment sizes and totals side by side
python3 - "$out" <<'PY' > "$out/digest.txt"
import re, sys
out = sys.argv[1]
def rd(n):
    try: return open(out + "/" + n).read()
    except OSError: return ""
segs = {}
for l in rd("proc_sysvipc_shm.txt").splitlines()[1:]:
    f = l.split()
    segs[f[1]] = (int(f[3]), int(f[14]) if len(f) > 14 else None)
pcp = {}
cur = None
for l in rd("pminfo-ipc-shm.txt").splitlines():
    if l.startswith("ipc.shm."): cur = l.strip(); continue
    m = re.match(r'\s+inst \[\d+ or "(\d+)"\] value (\S+)', l)
    if m and cur: pcp.setdefault(cur, {})[m.group(1)] = m.group(2); continue
    m = re.match(r'\s+value (\S+)', l)
    if m and cur: pcp[cur] = m.group(1)
print("segment  /proc/sysvipc/shm size  ipc.shm.segsz")
for sid, (size, rss) in sorted(segs.items()):
    print("%7s  %22d  %s" % (sid, size, pcp.get("ipc.shm.segsz", {}).get(sid, "-")))
tot = sum(s for s, r in segs.values()); res = sum(r or 0 for s, r in segs.values())
print("total allocated (sum of sizes, page rounded ~) %d  ipc.shm.tot %s" % (tot, pcp.get("ipc.shm.tot")))
print("total resident (sum of /proc rss)             %d  ipc.shm.rss %s" % (res, pcp.get("ipc.shm.rss")))
print("ipc.shm.max_segsz %s  ipc.shm.max_shmsys %s" % (pcp.get("ipc.shm.max_segsz"), pcp.get("ipc.shm.max_shmsys")))
PY
kill %1 2>/dev/null; wait 2>/dev/null
for k in 0x5ca1ab1e 0x5ca1ab1f 0x5ca1ab20; do ipcrm -M $k 2>/dev/null; done
rm -f "$out/.ready"
true
