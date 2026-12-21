#!/bin/bash
# daemon-probe.sh <auditctl>: can this machine use kernel audit? (run as root)
actl=${1:-auditctl}
echo "## kernel audit probe"
echo
echo '```'
uname -a
echo "cmdline: $(cat /proc/cmdline)"
grep -E '^CONFIG_AUDIT(SYSCALL)?=' "/boot/config-$(uname -r)" 2>/dev/null
echo "loginuid of this shell: $(cat /proc/self/loginuid 2>&1)"
echo "sessionid of this shell: $(cat /proc/self/sessionid 2>&1)"
echo "--- $actl -s"
"$actl" -s 2>&1
echo "--- $actl -l"
"$actl" -l 2>&1 | head -5
echo "--- netlink audit sockets (proto 9) in /proc/net/netlink"
awk 'NR == 1 || $2 == 9' /proc/net/netlink
echo "--- journald audit socket"
systemctl is-enabled systemd-journald-audit.socket 2>&1
systemctl is-active systemd-journald-audit.socket 2>&1
echo "--- auditd units"
systemctl list-units --all 'auditd*' 'audit*' 2>&1 | head
nproc
free -m
df -h / /mnt 2>/dev/null
echo '```'
