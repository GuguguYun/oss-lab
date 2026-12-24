#!/bin/bash
# usage: explore.sh <firejail source dir> <out dir> [test targets...]
# Runs firejail's own test targets one by one (each with a time limit, continuing
# after failures), then the fjprobe checks outside and inside sandboxes.
set -u
src=$1; out=$2; shift 2
mkdir -p "$out/tests"
here=$(cd "$(dirname "$0")" && pwd)
targets=${*:-"seccomp-extra firecfg capabilities apparmor appimage chroot fcopy private-etc fs filters environment profiles utils fnetfilter fnettrace network"}

{
  echo "kernel: $(uname -srm)"
  echo "distro: $(. /etc/os-release; echo "$PRETTY_NAME")"
  echo "firejail: $(firejail --version | head -1)"
  echo "landlock abi: $(python3 -c 'import ctypes,os; l=ctypes.CDLL(None,use_errno=True); print(l.syscall(444,None,0,1))' 2>&1)"
} | tee "$out/env.txt"

# 1. upstream test targets
printf 'target\trc\tseconds\tlast lines\n' > "$out/tests.tsv"
for t in $targets; do
  s=$(date +%s)
  ( cd "$src" && timeout -k 10 900 make test-"$t" ) > "$out/tests/$t.log" 2>&1
  rc=$?
  e=$(( $(date +%s) - s ))
  last=$(grep -a -E 'TESTING ERROR|TESTING SKIP|Error|error' "$out/tests/$t.log" | tail -2 | tr '\t\n' '  ' | cut -c1-200)
  printf '%s\t%s\t%s\t%s\n' "$t" "$rc" "$e" "$last" >> "$out/tests.tsv"
  echo "== test-$t rc=$rc ${e}s"
done

# 2. probes
gcc -O1 -Wall -o "$HOME/fjprobe" "$here/fjprobe.c" || exit 1
P=$HOME/fjprobe
run() { # name, then command
  local n=$1; shift
  timeout -k 5 120 "$@" > "$out/probe-$n.raw" 2> "$out/probe-$n.err"
  echo "rc=$?" >> "$out/probe-$n.err"
  grep -a -P '^\w+\t' "$out/probe-$n.raw" > "$out/probe-$n.tsv"
}
run outside "$P" sys mdwe ns proto
run seccomp firejail --noprofile --quiet --seccomp --seccomp-error-action=kill "$P" sys
run seccomp-block-secondary firejail --noprofile --quiet --seccomp --seccomp.block-secondary --seccomp-error-action=kill "$P" sys
run default-profile firejail --quiet --seccomp-error-action=kill "$P" sys mdwe ns proto
run mdwe firejail --noprofile --quiet --memory-deny-write-execute --seccomp-error-action=kill "$P" mdwe
run restrict-ns firejail --noprofile --quiet --restrict-namespaces --seccomp-error-action=kill "$P" ns
run restrict-ns-user firejail --noprofile --quiet --restrict-namespaces=user --seccomp-error-action=kill "$P" ns
run proto-unix firejail --noprofile --quiet --protocol=unix "$P" proto
run proto-unix-inet firejail --noprofile --quiet --protocol=unix,inet,inet6 "$P" proto

# merge into one table: group name outside <variants...>
python3 - "$out" <<'PY'
import sys, os, glob
out = sys.argv[1]
cols = ["outside","seccomp","seccomp-block-secondary","default-profile","mdwe","restrict-ns","restrict-ns-user","proto-unix","proto-unix-inet"]
data = {}
order = []
for c in cols:
    p = os.path.join(out, f"probe-{c}.tsv")
    if not os.path.exists(p): continue
    for line in open(p):
        g, n, r = line.rstrip("\n").split("\t")
        k = (g, n)
        if k not in data: data[k] = {}; order.append(k)
        data[k][c] = r
with open(os.path.join(out, "probes.tsv"), "w") as f:
    f.write("group\tname\t" + "\t".join(cols) + "\n")
    for k in order:
        f.write(f"{k[0]}\t{k[1]}\t" + "\t".join(data[k].get(c, "-") for c in cols) + "\n")
PY

# 3. landlock (functional checks only)
W=$HOME/ll-w; rm -rf "$W" "$HOME/ll-out"; mkdir -p "$W/d1" "$W/d2" "$HOME/ll-out"; echo x > "$W/d1/f"; echo x > "$W/d1/g"; echo x > "$HOME/ll-out/r"
cat > "$HOME/ll.py" <<'PY'
import os, sys, errno
W = sys.argv[1]; O = sys.argv[2]
def t(name, fn):
    try:
        fn(); print(f"landlock\t{name}\tok")
    except OSError as e:
        print(f"landlock\t{name}\terrno:{errno.errorcode.get(e.errno, e.errno)}")
t("read /etc/hostname", lambda: open("/etc/hostname").read())
t("read outside-write-dir file", lambda: open(O + "/r").read())
t("create file in write dir", lambda: open(W + "/new", "w").write("y"))
t("create file outside write dir", lambda: open(O + "/new", "w").write("y"))
t("rename within one dir", lambda: os.rename(W + "/d1/g", W + "/d1/g2"))
t("rename across dirs in write dir", lambda: os.rename(W + "/d1/f", W + "/d2/f"))
t("hard link across dirs in write dir", lambda: os.link(W + "/d1/g2", W + "/d2/h"))
t("hard link within one dir", lambda: os.link(W + "/d1/g2", W + "/d1/h"))
t("mkdir in write dir", lambda: os.mkdir(W + "/d3"))
t("mkfifo in write dir (no makeipc)", lambda: os.mkfifo(W + "/fifo"))
t("unlink in write dir", lambda: os.unlink(W + "/new"))
PY
timeout 60 firejail --noprofile --quiet --landlock.enforce --landlock.fs.read=/ --landlock.fs.write="$W" \
  --landlock.fs.execute=/usr --landlock.fs.execute=/lib --landlock.fs.execute=/lib64 --landlock.fs.execute=/bin \
  python3 "$HOME/ll.py" "$W" "$HOME/ll-out" > "$out/landlock.raw" 2> "$out/landlock.err"
echo "rc=$?" >> "$out/landlock.err"
grep -a -P '^landlock\t' "$out/landlock.raw" > "$out/landlock.tsv"
rm -rf "$W"; mkdir -p "$W/d1" "$W/d2"; echo x > "$W/d1/f"; echo x > "$W/d1/g"
python3 "$HOME/ll.py" "$W" "$HOME/ll-out" > "$out/landlock-outside.tsv" 2>&1
exit 0
