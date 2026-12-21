#!/bin/bash
# Collect seed logs: the upstream test logs, synthetic records, and (when
# sudo works) a real auditd log from this runner, split into small pieces.
#
# usage: seeds.sh SRCDIR OUTDIR
set -uo pipefail
src=$(realpath "$1")
out=$(mkdir -p "$2" && realpath "$2")
here=$(dirname "$(realpath "$0")")

for f in "$src"/auparse/test/*.log "$src"/src/test/*.log; do
	cp "$f" "$out/upstream-$(basename "$(dirname "$(dirname "$f")")")-$(basename "$f")"
done
python3 "$here/mkseeds.py" "$out/"

if sudo -n true 2>/dev/null; then
	sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -q auditd > /dev/null 2>&1
	sudo systemctl start auditd 2>/dev/null || true
	sudo auditctl -D > /dev/null 2>&1
	sudo auditctl -a always,exit -F arch=b64 -S execve,openat,connect,socket,bind,setsockopt,mount,chmod,kill,ptrace -k fz > /dev/null 2>&1
	sudo auditctl -w /etc/shadow -p rwa -k shadow > /dev/null 2>&1
	ls -la /tmp > /dev/null; cat /etc/hostname > /dev/null
	curl -s -m 2 http://127.0.0.1:9 > /dev/null 2>&1
	python3 -c 'import socket; s=socket.socket(socket.AF_UNIX); s.bind("\0fz"); s6=socket.socket(socket.AF_INET6); s6.bind(("::1",0))'
	sudo cat /etc/shadow > /dev/null
	sudo -u nobody true 2>/dev/null
	sudo useradd -M fzuser 2>/dev/null; sudo userdel fzuser 2>/dev/null
	sleep 2
	sudo auditctl -D > /dev/null 2>&1
	sudo cp /var/log/audit/audit.log "$out/real.full" 2>/dev/null &&
		sudo chown "$(id -u)" "$out/real.full" &&
		split -l 150 -d -a 3 "$out/real.full" "$out/real-" &&
		rm -f "$out/real.full"
	sudo systemctl stop auditd 2>/dev/null || true
fi
echo "seeds: $(ls "$out" | wc -l) files, $(du -sh "$out" | cut -f1)"
