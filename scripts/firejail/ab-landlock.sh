#!/bin/bash
# usage: ab-landlock.sh <label> <firejail source dir> <out tsv>
# Installs firejail from <src> and runs rename/link checks inside a Landlock
# sandbox whose write rule covers $HOME. Run once per side on the same runner.
set -u
label=$1; src=$2; out=$3
row() { printf '%s\t%s\t%s\n' "$label" "$1" "$2" | tee -a "$out"; }
( cd "$src" && ./configure --prefix=/usr > "../configure-$label.log" 2>&1 && make -j"$(nproc)" > "../build-$label.log" 2>&1 && sudo make install > "../install-$label.log" 2>&1 ) || { row build FAILED; tail -30 "../build-$label.log"; exit 0; }
row "firejail" "$(firejail --version | head -1)"

W=$HOME/ll; R=$HOME/ll-ro   # W: under the write rule ($HOME); R: also under $HOME but used read-only below
reset() {
  rm -rf "$W" "$R"; mkdir -p "$W/a/sub" "$W/b" "$W/bin" "$R"
  echo x > "$W/a/f"; echo x > "$W/a/g"; echo x > "$W/a/h"; echo x > "$W/a/sub/s"; echo x > "$W/a/t"; echo x > "$W/a/x"
  ( cd "$W" && git init -q repo && cd repo && mkdir a b && echo x > a/file && git add a/file && git -c user.name=t -c user.email=t@t commit -qm t )
}
cat > "$HOME/ll-ops.py" <<'PY'
import os, sys, errno
W = sys.argv[1]
def t(name, fn):
    try:
        fn(); print(f"{name}\tok")
    except OSError as e:
        print(f"{name}\t{errno.errorcode.get(e.errno, e.errno)}")
t("rename(a/f, b/f)", lambda: os.rename(W + "/a/f", W + "/b/f"))
t("link(a/g, b/g)", lambda: os.link(W + "/a/g", W + "/b/g"))
t("rename dir (a/sub, b/sub)", lambda: os.rename(W + "/a/sub", W + "/b/sub"))
t("rename(a/h, a/h2) same dir", lambda: os.rename(W + "/a/h", W + "/a/h2"))
t("rename(a/x, bin/x) gains execute", lambda: os.rename(W + "/a/x", W + "/bin/x"))
t("rename(a/t, /tmp/t) to a path without rules", lambda: os.rename(W + "/a/t", "/tmp/ll-t"))
t("create file outside write rule (/var/tmp)", lambda: open("/var/tmp/ll-new", "w").close())
PY
LL=(firejail --noprofile --quiet --landlock.fs.read=/ --landlock.fs.write="$HOME" --landlock.fs.write=/dev --landlock.fs.execute=/usr --landlock.fs.execute="$W/bin" --landlock.enforce)
reset
while IFS=$'\t' read -r name res; do row "python: $name" "$res"; done < <("${LL[@]}" python3 "$HOME/ll-ops.py" "$W" 2>&1 | grep -P '\t')
reset
row "ln a/f b/f" "$("${LL[@]}" ln "$W/a/f" "$W/b/f" 2>&1 | tr '\n' ' '; echo "rc=${PIPESTATUS[0]}")"
reset
row "git mv a/file b/file" "$(cd "$W/repo" && "${LL[@]}" git mv a/file b/file 2>&1 | tr '\n' ' '; echo "rc=${PIPESTATUS[0]}")"
reset
r=$(cd "$W" && "${LL[@]}" gio trash "$W/a/f" 2>&1; echo "rc=$?")
row "gio trash a/f" "$(echo "$r" | tr '\n' ' ' | cut -c1-160) in-trash=$(ls "$HOME/.local/share/Trash/files" 2>/dev/null | grep -c '^f')"
rm -rf "$HOME/.local/share/Trash"
reset
r=$("${LL[@]}" mv "$W/a/sub" "$W/b/" 2>&1; echo "rc=$?")
row "mv a/sub b/ (directory)" "$(echo "$r" | tr '\n' ' ') moved=$([ -e "$W/b/sub/s" ] && echo yes || echo no)"
reset
# default profile (includes landlock-common.inc) with --landlock.enforce
row "default profile + --landlock.enforce: python rename(a/f, b/f)" "$(firejail --quiet --landlock.enforce python3 -c "import os; os.rename('$W/a/f', '$W/b/f'); print('ok')" 2>&1 | tail -1)"
exit 0
