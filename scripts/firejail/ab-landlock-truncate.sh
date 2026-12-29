#!/bin/bash
# usage: ab-landlock-truncate.sh <label> <out tsv> <fakeabi.so>
# Runs truncate checks against the firejail that is currently installed
# (installed by ab-landlock.sh for the same <label> just before).
#  1. as the runner user, on the running kernel's Landlock ABI;
#  2. as root with LD_PRELOAD=<fakeabi.so>, which makes the ABI version query
#     (landlock_create_ruleset(NULL, 0, LANDLOCK_CREATE_RULESET_VERSION))
#     return FAKE_LANDLOCK_ABI, to see which access rights firejail asks the
#     kernel to handle for each ABI version.
set -u
label=$1; out=$2; fake=$3
row() { printf '%s\t%s\t%s\n' "$label" "$1" "$2" | tee -a "$out"; }

# firejail mounts a private tmpfs on /var/tmp, so the read-only files live in
# $HOME (outside the write rule) and, for the default profile, whose
# landlock-common.inc allows writing all of $HOME, in /opt.
W=$HOME/project     # under --landlock.fs.write=$HOME/project
RO=$HOME/ro         # only under --landlock.fs.read=/ (writable by DAC)
RO2=/opt/lt-ro      # not under any write rule of landlock-common.inc
reset() {
  rm -rf "$W" "$RO"; mkdir -p "$W/a" "$W/b" "$RO"
  sudo rm -rf "$RO2"; sudo install -d -o "$(id -u)" -g "$(id -g)" "$RO2"
  for f in f1 f2 f3 f4 f5 f6 f7 f8 src; do printf 'hello\n' > "$W/$f"; printf 'hello\n' > "$RO/$f"; printf 'hello\n' > "$RO2/$f"; done
  printf 'hello\n' > "$HOME/notes.txt"
  echo x > "$W/a/r"
}
cat > "$HOME/lt-ops.py" <<'PY'
import os, sys, errno
W, RO = sys.argv[1], sys.argv[2]
def t(name, fn, path):
    try:
        fn(); r = "ok"
    except OSError as e:
        r = errno.errorcode.get(e.errno, str(e.errno))
    try:
        size = os.stat(path).st_size
    except OSError:
        size = "?"
    print(f"{name}\t{r}, size {size}")
def otrunc(p):
    os.close(os.open(p, os.O_WRONLY | os.O_TRUNC))
def ftrunc(p):
    fd = os.open(p, os.O_RDWR)
    try:
        os.ftruncate(fd, 0)
    finally:
        os.close(fd)
def creat(p):
    os.close(os.open(p, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644))
t("write rule: truncate(2)", lambda: os.truncate(W + "/f1", 0), W + "/f1")
t("write rule: open(O_WRONLY|O_TRUNC)", lambda: otrunc(W + "/f2"), W + "/f2")
t("write rule: ftruncate(2) on an O_RDWR fd", lambda: ftrunc(W + "/f3"), W + "/f3")
t("write rule: creat(2) over an existing file", lambda: creat(W + "/f4"), W + "/f4")
t("read-only: truncate(2)", lambda: os.truncate(RO + "/f1", 0), RO + "/f1")
t("read-only: open(O_WRONLY|O_TRUNC)", lambda: otrunc(RO + "/f2"), RO + "/f2")
t("read-only: open(O_RDWR)", lambda: os.close(os.open(RO + "/f3", os.O_RDWR)), RO + "/f3")
t("rename(a/r, b/r) between directories", lambda: os.rename(W + "/a/r", W + "/b/r"), W + "/b/r")
PY
RULES=(--landlock.fs.read=/ --landlock.fs.write="$W" --landlock.fs.write=/dev --landlock.fs.execute=/usr --landlock.enforce)

# 1. running kernel, runner user
reset
row "commit message example: truncate ~/notes.txt (write rule only for ~/project)" "$(firejail --noprofile --quiet --landlock.fs.read=/ --landlock.fs.write="$HOME/project" --landlock.fs.execute=/usr --landlock.enforce python3 -c 'import os; os.truncate(os.path.expanduser("~/notes.txt"), 0)' 2>&1 | tail -1 | cut -c1-120 | tr '\n' ' '; echo "rc=${PIPESTATUS[0]} size=$(stat -c %s "$HOME/notes.txt")")"
reset
while IFS=$'\t' read -r name res; do row "python: $name" "$res"; done < <(firejail --noprofile --quiet "${RULES[@]}" python3 "$HOME/lt-ops.py" "$W" "$RO" 2>&1 | grep -P '\t')
reset
row "sh: echo new > ~/project/f5 (O_TRUNC)" "$(firejail --noprofile --quiet "${RULES[@]}" sh -c "echo new > $W/f5" 2>&1 | tr '\n' ' '; echo "rc=${PIPESTATUS[0]} content=$(cat "$W/f5")")"
row "cp over an existing file under the write rule" "$(firejail --noprofile --quiet "${RULES[@]}" cp "$W/src" "$W/f6" 2>&1 | tr '\n' ' '; echo "rc=${PIPESTATUS[0]}")"
row "sh: echo x > /dev/null" "$(firejail --noprofile --quiet "${RULES[@]}" sh -c 'echo x > /dev/null' 2>&1 | tr '\n' ' '; echo "rc=${PIPESTATUS[0]}")"
row "coreutils truncate -s 0 (read-only path)" "$(firejail --noprofile --quiet "${RULES[@]}" truncate -s 0 "$RO/f4" 2>&1 | tr '\n' ' '; echo "rc=${PIPESTATUS[0]} size=$(stat -c %s "$RO/f4")")"
reset
row "default profile + --landlock.enforce: echo hi > ~/project/f7" "$(firejail --quiet --landlock.enforce sh -c "echo hi > $W/f7 && cat $W/f7" 2>&1 | tail -1)"
row "default profile + --landlock.enforce: python truncate(2) ~/project/f8" "$(firejail --quiet --landlock.enforce python3 -c "import os; os.truncate('$W/f8', 0); print('ok, size', os.stat('$W/f8').st_size)" 2>&1 | tail -1)"
row "default profile + --landlock.enforce: python truncate(2) /opt/lt-ro/f5" "$(firejail --quiet --landlock.enforce python3 -c "
import os, errno
try:
    os.truncate('$RO2/f5', 0); r = 'ok'
except OSError as e:
    r = errno.errorcode[e.errno]
print(r + ', size', os.stat('$RO2/f5').st_size)" 2>&1 | tail -1)"

# 2. ABI version as seen by firejail forced with LD_PRELOAD (as root, so that
#    the preload applies to the setuid binary)
for abi in 1 2 3; do
  reset
  log=$(sudo env LD_PRELOAD="$fake" FAKE_LANDLOCK_ABI=$abi firejail --noprofile --debug "${RULES[@]}" python3 "$HOME/lt-ops.py" "$W" "$RO" 2>&1)
  echo "$log" > "debug-$label-abi$abi.log"
  row "forced ABI $abi: ruleset" "$(echo "$log" | grep -o 'Creating Landlock ruleset (abi=[0-9]* fs=[0-9a-f]*)' | head -1)"
  row "forced ABI $abi: write rule" "$(echo "$log" | grep -o 'll_fs_write: Adding Landlock rule (abi=[0-9]* fs=[0-9a-f]*)' | head -1)"
  row "forced ABI $abi: read-only: truncate(2)" "$(echo "$log" | grep -P '^read-only: truncate\(2\)\t' | cut -f2)"
  row "forced ABI $abi: write rule: open(O_WRONLY|O_TRUNC)" "$(echo "$log" | grep -P '^write rule: open\(O_WRONLY\|O_TRUNC\)\t' | cut -f2)"
  row "forced ABI $abi: rename between directories" "$(echo "$log" | grep -P '^rename\(a/r, b/r\)' | cut -f2)"
done
exit 0
