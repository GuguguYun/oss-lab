#!/bin/bash
# usage: ab-apparmor.sh <label> <firejail source dir> <out tsv>
# Configures firejail with --enable-apparmor, installs it, loads the installed
# firejail-default AppArmor profile and checks whether a program running under
# `firejail --apparmor` can create a user namespace (what the `userns` rule in
# etc/apparmor/4/firejail-default is for).
set -u
label=$1; src=$2; out=$3
row() { printf '%s\t%s\t%s\n' "$label" "$1" "$2" | tee -a "$out"; }
cd "$src"
if ./configure --prefix=/usr --enable-apparmor > "../configure-$label.log" 2>&1; then
  row "configure --enable-apparmor" "ok"
else
  row "configure --enable-apparmor" "FAILED: $(grep -m1 'configure: error' "../configure-$label.log" | cut -c1-120)"
  exit 0
fi
row "HAVE_APPARMOR4 in config.mk" "'$(sed -n 's/^HAVE_APPARMOR4=//p' config.mk)'"
make -j"$(nproc)" > "../build-$label.log" 2>&1 || { row build FAILED; tail -30 "../build-$label.log"; exit 0; }
sudo make install > "../install-$label.log" 2>&1 || { row install FAILED; tail -30 "../install-$label.log"; exit 0; }
row "installed profile from" "$(grep -o 'etc/apparmor/[34]/firejail-default' "../install-$label.log" | head -1)"
row "userns rule in /etc/apparmor.d/firejail-default" "$(grep -c '^userns,' /etc/apparmor.d/firejail-default)"
if sudo apparmor_parser -r /etc/apparmor.d/firejail-default 2> "../parser-$label.err"; then
  row "apparmor_parser -r firejail-default" ok
else
  row "apparmor_parser -r firejail-default" "FAILED: $(head -1 "../parser-$label.err")"
fi
row "confinement inside firejail --apparmor" "$(firejail --noprofile --quiet --apparmor cat /proc/self/attr/current 2>&1 | tr -d '\0' | head -1)"
py='import os,errno
try:
    os.unshare(os.CLONE_NEWUSER); print("ok")
except OSError as e:
    print(errno.errorcode[e.errno])'
row "unshare(CLONE_NEWUSER), no firejail" "$(python3 -c "$py" 2>&1 | tail -1)"
row "unshare(CLONE_NEWUSER), firejail --noprofile" "$(firejail --noprofile --quiet python3 -c "$py" 2>&1 | tail -1)"
row "unshare(CLONE_NEWUSER), firejail --noprofile --apparmor" "$(firejail --noprofile --quiet --apparmor python3 -c "$py" 2>&1 | tail -1)"
r=$(firejail --noprofile --quiet --apparmor bwrap --unshare-user --ro-bind / / true 2>&1; echo "rc=$?")
row "bwrap --unshare-user true, firejail --noprofile --apparmor" "$(echo "$r" | tr '\n' ' ' | cut -c1-120)"
r=$(firejail --noprofile --quiet --apparmor unshare --user true 2>&1; echo "rc=$?")
row "unshare --user true, firejail --noprofile --apparmor" "$(echo "$r" | tr '\n' ' ' | cut -c1-120)"
exit 0
