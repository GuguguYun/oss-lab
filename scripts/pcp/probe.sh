#!/bin/bash
# Probe a freshly installed PCP on a GitHub runner: every metric's fetch status,
# and pcp-<tool> output side by side with the native tool / the /proc file it
# models.  Output goes to $1 (default out/).
set -u
out=${1:-out}
mkdir -p "$out"/native "$out"/pcp "$out"/proc
T="timeout 120"

run() { # name cmd...
  local d=$1 n=$2; shift 2
  { echo "\$ $*"; $T "$@"; echo "[exit $?]"; } > "$out/$d/$n.txt" 2>&1
}

# ---- background activity so rates are not all zero -------------------------
python3 - <<'PY' &
import socket, threading, time
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 45678)); s.listen(16)
s6 = socket.socket(socket.AF_INET6); s6.bind(("::1", 45679)); s6.listen(4)
u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); u.bind(("127.0.0.1", 45680))
conns = []
def acc():
    while True:
        c, _ = s.accept(); conns.append(c)
threading.Thread(target=acc, daemon=True).start()
cl = [socket.create_connection(("127.0.0.1", 45678)) for _ in range(5)]
end = time.time() + 600
while time.time() < end:
    for c in cl: c.sendall(b"x" * 4096)
    time.sleep(0.05)
PY
ipcmk -M 65536 >/dev/null; ipcmk -M 1048576 >/dev/null; ipcmk -Q >/dev/null; ipcmk -S 3 >/dev/null
(dd if=/dev/zero of="$HOME/ddfile" bs=1M count=2000 oflag=direct status=none; sync) &
(stress-ng --cpu 1 --vm 1 --vm-bytes 256M --timeout 400s >/dev/null 2>&1) &
sleep 5

# ---- environment --------------------------------------------------------------
{ uname -a; echo; cat /etc/os-release | head -3; echo; lscpu; echo; pminfo -f pmcd.version 2>&1; } > "$out/env.txt" 2>&1
for f in meminfo stat vmstat diskstats interrupts softirqs buddyinfo zoneinfo loadavg uptime \
         cpuinfo net/dev net/snmp net/snmp6 net/netstat net/sockstat net/sockstat6 swaps \
         pressure/cpu pressure/memory pressure/io pressure/irq sys/fs/file-nr; do
  n=$(echo $f | tr / _); cat /proc/$f > "$out/proc/$n.txt" 2>&1
done
sudo cat /proc/slabinfo > "$out/proc/slabinfo.txt" 2>&1
sysvipc=$(ls /proc/sysvipc); for f in $sysvipc; do cat /proc/sysvipc/$f > "$out/proc/sysvipc_$f.txt"; done

# ---- every metric: fetch status ---------------------------------------------
pmprobe > "$out/pmprobe.txt" 2>&1
awk '$2 < 0' "$out/pmprobe.txt" > "$out/pmprobe-errors.txt"
pmprobe -I > "$out/pmprobe-I.txt" 2>&1 || true
for t in kernel mem swap network disk hinv filesys cgroup ipc vfs swapdev quota nfs nfs3 nfs4 rpc xfs pmda pmcd zram tmpfs; do
  pminfo -f $t >> "$out/pminfo-f.txt" 2>&1
done
pminfo -dmt > "$out/pminfo-dmt.txt" 2>&1 || true

# ---- side by side -------------------------------------------------------------
run native free free -k -w;            run pcp free pcp free -k
run native free-t free -t -k;          run pcp free-t pcp free -t -k
run native uptime uptime;              run pcp uptime pcp uptime
run native ipcs ipcs -a;               run pcp ipcs pcp ipcs -a
run native ipcs-u ipcs -u;             run pcp ipcs-u pcp ipcs -u
run native ipcs-l ipcs -l;             run pcp ipcs-l pcp ipcs -l
run native numastat numastat;          run pcp numastat pcp numastat
run native ss-tan ss -t -a -n;         run pcp ss-tan pcp ss -t -a -n
run native ss-uan ss -u -a -n;         run pcp ss-uan pcp ss -u -a -n
run native ss-tln6 ss -t -l -n -6;     run pcp ss-tln6 pcp ss -t -l -n -6
run native ss-tie ss -t -i -e -n;      run pcp ss-tie pcp ss -t -i -e -n
run native ps ps -eo pid,ppid,user,stat,nlwp,vsz,rss,pcpu,pmem,comm;  run pcp ps pcp ps -e
run native ps-ef ps -ef;               run pcp ps-ef pcp ps -ef
run native iostat iostat -x -k 1 3;    run pcp iostat pcp iostat -x t -t 1 -s 3
run native mpstat mpstat -P ALL 1 3;   run pcp mpstat pcp mpstat -P ALL -t 1 -s 3
run native mpstat-I mpstat -I ALL 1 1; run pcp mpstat-I pcp mpstat -I ALL -t 1 -s 2
run native pidstat pidstat 1 2;        run pcp pidstat pcp pidstat -t 1 -s 2
run native pidstat-r pidstat -r 1 1;   run pcp pidstat-r pcp pidstat -r -t 1 -s 2
run native vmstat vmstat 1 3;          run pcp vmstat pcp vmstat 1 3
run native vmstat-s vmstat -s;         run pcp meminfo pcp meminfo
run native netstat-s netstat -s;       run pcp netstat pcp netstat
run native nstat nstat -az
run pcp buddyinfo pcp buddyinfo;       run pcp zoneinfo pcp zoneinfo
run pcp slabinfo sudo -E pcp slabinfo; run native slabtop sudo slabtop -o
run pcp summary pcp summary
run pcp atop-P pcp atop -P CPU,cpu,MEM,SWP,DSK,NET,PRC 1 2
run native atop-P atop -P CPU,cpu,MEM,SWP,DSK,NET,PRC 1 2
run pcp dstat pcp dstat -tcmndgy 1 3
run native sar sar -A 1 1
for t in "$out"/pcp/*.txt; do grep -l -E "Traceback|Error|error:|exception" "$t"; done > "$out/pcp-tool-errors.txt" 2>/dev/null
kill $(jobs -p) 2>/dev/null; wait 2>/dev/null; rm -f "$HOME/ddfile"; true
