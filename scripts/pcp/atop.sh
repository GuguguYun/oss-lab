#!/bin/bash
# pcp atop MEM line shm fields vs the distro atop, with 1GiB of resident
# SysV shared memory (below 4GiB, so the PMDA's 32-bit limit is not hit).
set -u
out=${1:-out}
mkdir -p "$out"
python3 - "$out" <<'PY' &
import ctypes, ctypes.util, os, sys, time
out = sys.argv[1]
libc = ctypes.CDLL(ctypes.util.find_library("c"), use_errno=True)
libc.shmget.restype = ctypes.c_int
libc.shmget.argtypes = [ctypes.c_int, ctypes.c_size_t, ctypes.c_int]
libc.shmat.restype = ctypes.c_void_p
libc.shmat.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_int]
i = libc.shmget(0x5ca1ab21, 1 << 30, 0o1000 | 0o600)
addr = libc.shmat(i, None, 0)
ctypes.memset(addr, 1, 1 << 30)
open(out + "/.ready", "w").close()
time.sleep(600)
PY
for i in $(seq 1 120); do [ -e "$out/.ready" ] && break; sleep 1; done
sleep 2
ipcs -m -u > "$out/native-ipcs-u.txt" 2>&1
pminfo -f ipc.shm.rss ipc.shm.swp > "$out/pminfo-shm.txt" 2>&1
TERM=dumb COLUMNS=200 LINES=60 timeout 60 pcp atop 1 1 < /dev/null > "$out/pcp-atop-screen.txt" 2>&1
# a 200-column interactive screen (the MEM line only has room for shrss there)
command -v tmux > /dev/null || sudo apt-get install -y -q tmux > /dev/null 2>&1
tmux new-session -d -s pa -x 200 -y 50 "pcp atop 2"
sleep 8; tmux capture-pane -p -t pa > "$out/pcp-atop-tmux.txt"; tmux kill-session -t pa
# the distro atop, unpacked next to pcp-atop (the packages conflict)
mkdir -p "$out/native" && cd "$out/native" && apt-get download atop > /dev/null 2>&1 && dpkg -x atop_*.deb root && cd - > /dev/null
na=$(ls "$out"/native/root/usr/bin/atop 2>/dev/null)
[ -n "$na" ] && TERM=dumb COLUMNS=200 LINES=60 timeout 60 sudo "$na" 1 1 < /dev/null > "$out/native-atop-screen.txt" 2>&1
if [ -n "$na" ]; then
  tmux new-session -d -s na -x 200 -y 50 "sudo $na 2"
  sleep 8; tmux capture-pane -p -t na > "$out/native-atop-tmux.txt"; tmux kill-session -t na
fi
{
  echo "--- ipcs -m -u"; grep -E "pages (allocated|resident)" "$out/native-ipcs-u.txt"
  echo "--- pminfo"; grep -E "^ipc|value" "$out/pminfo-shm.txt"
  echo "--- pcp atop MEM line(s)"; grep -E "shrss|shswp" "$out/pcp-atop-screen.txt" | head -2
  echo "--- distro atop MEM line(s)"; grep -E "shrss|shswp" "$out/native-atop-screen.txt" 2>/dev/null | head -2
  echo "--- pcp atop, 200 columns"; grep -E "shrss|shswp" "$out/pcp-atop-tmux.txt" | head -2
  echo "--- distro atop, 200 columns"; grep -E "shrss|shswp" "$out/native-atop-tmux.txt" 2>/dev/null | head -2
} > "$out/digest.txt"
rm -rf "$out/native/root" "$out/.ready"
kill %1 2>/dev/null; wait 2>/dev/null
ipcrm -M 0x5ca1ab21 2>/dev/null
true
