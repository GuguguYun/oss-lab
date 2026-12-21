#!/usr/bin/env python3
"""Write synthetic audit log seeds, one small log per file.

usage: mkseeds.py OUTDIR

Covers the record types and field encodings that libauparse interprets
specially: hex encoded strings, EXECVE argument splitting, PROCTITLE with
NULs, SOCKADDR families, AVC, enriched records with the 0x1d separator,
node= prefixes, multi-record syscall events, user space messages.
"""
import os
import sys

out = sys.argv[1]
os.makedirs(out, exist_ok=True)

GS = "\x1d"


def hexs(s):
    return s.encode().hex().upper()


def ts(n):
    return "msg=audit(1700000000.%03d:%d): " % (n % 1000, 1000 + n)


SYSCALLS = [
    ("59", "execve"), ("2", "open"), ("257", "openat"), ("41", "socket"),
    ("42", "connect"), ("43", "accept"), ("49", "bind"), ("54", "setsockopt"),
    ("16", "ioctl"), ("157", "prctl"), ("9", "mmap"), ("56", "clone"),
    ("101", "ptrace"), ("62", "kill"), ("165", "mount"), ("166", "umount2"),
    ("90", "chmod"), ("92", "chown"), ("105", "setuid"), ("160", "setrlimit"),
    ("161", "chroot"), ("72", "fcntl"), ("233", "epoll_ctl"), ("321", "bpf"),
    ("317", "seccomp"), ("437", "openat2"), ("435", "clone3"),
    ("188", "setxattr"), ("10", "mprotect"), ("308", "setns"),
    ("272", "unshare"), ("228", "clock_settime"), ("31", "shmctl"),
    ("117", "setresuid"), ("135", "personality"), ("441", "epoll_pwait2"),
]

SOCKADDRS = [
    "0200005000000000", "02000016C0A80101", "0A000050000000000000000000000000000000000000000100000000",
    "01002F746D702F736F636B", "0100002F6162737472616374", "10000000000000000000000000",
    "110000030000000200000000000000000000", "2C00", "1E00000000000000",
    "0200", "0A00", "01", "", "FFFF", "0F00000000000000",
]

seeds = {}


def syscall_event(n, sc, extra="", arch="c000003e", items=1):
    e = ts(n)
    lines = [
        "type=SYSCALL %sarch=%s syscall=%s success=yes exit=3 a0=7ffd1 a1=80000 a2=1b6 a3=0 items=%d ppid=1 pid=%d auid=1000 uid=0 gid=0 euid=0 suid=0 fsuid=0 egid=0 sgid=0 fsgid=0 tty=pts0 ses=3 comm=\"cat\" exe=\"/usr/bin/cat\" subj=unconfined key=\"watch\"%s"
        % (e, arch, sc, items, 100 + n, extra),
        "type=CWD %scwd=\"/home/user\"" % e,
        "type=PATH %sitem=0 name=\"/etc/shadow\" inode=393 dev=fd:00 mode=0100640 ouid=0 ogid=42 rdev=00:00 nametype=NORMAL cap_fp=0 cap_fi=0 cap_fe=0 cap_fver=0 cap_frootid=0" % e,
        "type=PROCTITLE %sproctitle=%s" % (e, hexs("cat\0/etc/shadow")),
        "type=EOE %s" % e,
    ]
    return lines


n = 0
for nr, name in SYSCALLS:
    n += 1
    seeds["sys-%s" % name] = syscall_event(n, nr)

# Enriched (ENRICHED log_format) variants
n += 1
ev = syscall_event(n, "257")
ev[0] += GS + "ARCH=x86_64 SYSCALL=openat AUID=\"user\" UID=\"root\" GID=\"root\" EUID=\"root\" SUID=\"root\" FSUID=\"root\" EGID=\"root\" SGID=\"root\" FSGID=\"root\""
ev[2] += GS + "OUID=\"root\" OGID=\"shadow\""
seeds["enriched-openat"] = ev

# EXECVE argument encodings
n += 1
e = ts(n)
seeds["execve-basic"] = syscall_event(n, "59") + [
    "type=EXECVE %sargc=3 a0=\"ls\" a1=\"-la\" a2=%s" % (e, hexs("/tmp/a b")),
]
n += 1
e = ts(n)
seeds["execve-split"] = [
    "type=SYSCALL %sarch=c000003e syscall=59 success=yes exit=0 a0=1 a1=2 a2=3 a3=4 items=2 ppid=1 pid=5 auid=0 uid=0 gid=0 euid=0 suid=0 fsuid=0 egid=0 sgid=0 fsgid=0 tty=(none) ses=1 comm=\"sh\" exe=\"/bin/sh\" key=(null)" % e,
    "type=EXECVE %sargc=2 a0=\"sh\" a1_len=20" % e,
    "type=EXECVE %sa1[0]=%s" % (e, hexs("0123456789")),
    "type=EXECVE %sa1[1]=%s" % (e, hexs("abcdefghij")),
    "type=PROCTITLE %sproctitle=7368002D63006563686F" % e,
]

# SOCKADDR families
for i, sa in enumerate(SOCKADDRS):
    n += 1
    e = ts(n)
    seeds["sockaddr-%d" % i] = [
        "type=SYSCALL %sarch=c000003e syscall=42 success=no exit=-111 a0=3 a1=7ffc a2=10 a3=0 items=0 ppid=1 pid=7 auid=0 uid=0 gid=0 euid=0 suid=0 fsuid=0 egid=0 sgid=0 fsgid=0 tty=(none) ses=1 comm=\"curl\" exe=\"/usr/bin/curl\" key=\"net\"" % e,
        "type=SOCKADDR %ssaddr=%s" % (e, sa),
        "type=PROCTITLE %sproctitle=6375726C" % e,
    ]

singles = {
    "user-login": "type=USER_LOGIN {e}pid=2027 uid=0 auid=1000 ses=1 subj=unconfined msg='op=login id=1000 exe=\"/usr/sbin/sshd\" hostname=10.0.0.1 addr=10.0.0.1 terminal=ssh res=success'",
    "user-auth-fail": "type=USER_AUTH {e}pid=1 uid=0 auid=4294967295 ses=4294967295 msg='op=PAM:authentication grantors=? acct=\"root\" exe=\"/usr/sbin/sshd\" hostname=1.2.3.4 addr=1.2.3.4 terminal=ssh res=failed'",
    "user-acct": "type=USER_ACCT {e}pid=1 uid=0 auid=1000 ses=2 msg='op=PAM:accounting grantors=pam_unix acct=\"bob\" exe=\"/usr/bin/sudo\" hostname=? addr=? terminal=/dev/pts/0 res=success'",
    "cred-acq": "type=CRED_ACQ {e}pid=1 uid=0 auid=1000 ses=2 msg='op=PAM:setcred grantors=pam_env,pam_unix acct=\"root\" exe=\"/usr/bin/sudo\" hostname=? addr=? terminal=/dev/pts/0 res=success'",
    "user-cmd": "type=USER_CMD {e}pid=1 uid=1000 auid=1000 ses=2 msg='cwd=\"/home/bob\" cmd=" + hexs("ls -la /root") + " exe=\"/usr/bin/sudo\" terminal=pts/0 res=success'",
    "user-start": "type=USER_START {e}pid=1 uid=0 auid=1000 ses=2 msg='op=PAM:session_open grantors=pam_limits acct=\"root\" exe=\"/usr/bin/sudo\" hostname=? addr=? terminal=/dev/pts/0 res=success'",
    "user-end": "type=USER_END {e}pid=1 uid=0 auid=1000 ses=2 msg='op=PAM:session_close grantors=pam_limits acct=\"root\" exe=\"/usr/bin/sudo\" hostname=? addr=? terminal=/dev/pts/0 res=success'",
    "login": "type=LOGIN {e}pid=2027 uid=0 subj=unconfined old-auid=4294967295 auid=1000 tty=(none) old-ses=4294967295 ses=5 res=1",
    "avc": "type=AVC {e}avc:  denied  {{ read write }} for  pid=1 comm=\"httpd\" name=\"index.html\" dev=\"dm-0\" ino=12 scontext=system_u:system_r:httpd_t:s0 tcontext=unconfined_u:object_r:user_home_t:s0 tclass=file permissive=0",
    "avc-granted": "type=AVC {e}avc:  granted  {{ setenforce }} for  pid=1 comm=\"setenforce\" scontext=a:b:c:s0 tcontext=a:b:c:s0 tclass=security",
    "user-avc": "type=USER_AVC {e}pid=1 uid=81 auid=4294967295 ses=4294967295 subj=system_u:system_r:system_dbusd_t:s0 msg='avc:  denied  {{ send_msg }} for msgtype=method_return dest=:1.2 spid=1 tpid=2 scontext=a:b:c:s0 tcontext=d:e:f:s0 tclass=dbus permissive=0  exe=\"/usr/bin/dbus-daemon\" sauid=81 hostname=? addr=? terminal=?'",
    "apparmor": "type=AVC {e}apparmor=\"DENIED\" operation=\"open\" profile=\"/usr/sbin/cupsd\" name=\"/etc/x\" pid=1 comm=\"cupsd\" requested_mask=\"r\" denied_mask=\"r\" fsuid=0 ouid=0",
    "anom-abend": "type=ANOM_ABEND {e}auid=1000 uid=1000 gid=1000 ses=1 subj=unconfined pid=4 comm=\"a.out\" exe=\"/tmp/a.out\" sig=11 res=1",
    "anom-promisc": "type=ANOM_PROMISCUOUS {e}dev=eth0 prom=256 old_prom=0 auid=1000 uid=0 gid=0 ses=1",
    "netfilter-cfg": "type=NETFILTER_CFG {e}table=filter family=2 entries=4 op=xt_replace pid=1 subj=unconfined comm=\"iptables\"",
    "netfilter-pkt": "type=NETFILTER_PKT {e}mark=0x0 saddr=10.0.0.1 daddr=10.0.0.2 proto=6 sport=1 dport=22 ipid=0 inif=eth0 outif=? macproto=0x0800",
    "config-change": "type=CONFIG_CHANGE {e}auid=1000 ses=1 subj=unconfined op=add_rule key=\"k\" list=4 res=1",
    "daemon-start": "type=DAEMON_START {e}op=start ver=4.2.2 format=enriched kernel=6.8.0 auid=4294967295 pid=1 uid=0 ses=4294967295 subj=unconfined res=success",
    "service-start": "type=SERVICE_START {e}pid=1 uid=0 auid=4294967295 ses=4294967295 subj=unconfined msg='unit=sshd comm=\"systemd\" exe=\"/usr/lib/systemd/systemd\" hostname=? addr=? terminal=? res=success'",
    "bpf": "type=BPF {e}prog-id=75 op=LOAD",
    "tty": "type=TTY {e}tty pid=1 uid=0 auid=1000 ses=1 major=136 minor=0 comm=\"bash\" data=" + hexs("ls\r\x1b[A\x7f\t"),
    "user-tty": "type=USER_TTY {e}pid=1 uid=0 auid=1000 ses=1 msg='data=" + hexs("echo hi\n") + "'",
    "seccomp": "type=SECCOMP {e}auid=1000 uid=1000 gid=1000 ses=1 subj=unconfined pid=1 comm=\"x\" exe=\"/x\" sig=31 arch=c000003e syscall=41 compat=0 ip=0x7f code=0x0",
    "kern-module": "type=KERN_MODULE {e}name=\"nf_tables\"",
    "mac-policy": "type=MAC_POLICY_LOAD {e}auid=4294967295 ses=4294967295 lsm=selinux res=1",
    "mac-status": "type=MAC_STATUS {e}enforcing=1 old_enforcing=0 auid=1000 ses=1 enabled=1 old-enabled=1 lsm=selinux res=1",
    "integrity": "type=INTEGRITY_DATA {e}pid=1 uid=0 auid=0 ses=1 op=appraise_data cause=missing-hash comm=\"x\" name=\"/bin/x\" dev=\"sda\" ino=1 res=0",
    "fanotify": "type=FANOTIFY {e}resp=2 fan_type=1 fan_info=3137 subj_trust=3 obj_trust=5",
    "openat2": "type=OPENAT2 {e}oflag=0300 mode=0600 resolve=0xa",
    "time-inj": "type=TIME_INJOFFSET {e}sec=-16 nsec=124887145",
    "time-adj": "type=TIME_ADJNTPVAL {e}op=status old=64 new=8256",
    "uringop": "type=URINGOP {e}uring_op=19 success=yes exit=0 items=0 ppid=1 pid=2 uid=0 gid=0 euid=0 suid=0 fsuid=0 egid=0 sgid=0 fsgid=0 subj=unconfined key=(null)",
    "mmap": "type=MMAP {e}fd=3 flags=0x2",
    "capset": "type=CAPSET {e}pid=1 cap_pi=0000003fffffffff cap_pp=0000003fffffffff cap_pe=0000003fffffffff cap_pa=0",
    "bprm-fcaps": "type=BPRM_FCAPS {e}fver=2 fp=0000000000003000 fi=0 fe=1 old_pp=0 old_pi=0 old_pe=0 old_pa=0 pp=3000 pi=0 pe=3000 pa=0 frootid=0",
    "obj-pid": "type=OBJ_PID {e}opid=1 oauid=-1 ouid=0 oses=-1 obj=unconfined ocomm=\"systemd\"",
    "ipc": "type=IPC {e}ouid=0 ogid=0 mode=0600 obj=unconfined",
    "mq-open": "type=MQ_OPEN {e}oflag=0x40 mode=0644 mq_flags=0x0 mq_maxmsg=10 mq_msgsize=8192 mq_curmsgs=0",
    "fd-pair": "type=FD_PAIR {e}fd0=3 fd1=4",
    "netfilter": "type=NETFILTER_CFG {e}table=nat:2;?:0 family=10 entries=0 op=nft_register_table pid=1 subj=unconfined comm=\"nft\"",
    "virt-machine": "type=VIRT_MACHINE_ID {e}pid=1 uid=0 auid=4294967295 ses=4294967295 msg='virt=kvm vm=\"guest\" uuid=7b6f-1 vm-ctx=a:b:c:s0 img-ctx=a:b:c:s0 model=selinux exe=\"/usr/sbin/libvirtd\" hostname=? addr=? terminal=? res=success'",
    "crypto": "type=CRYPTO_KEY_USER {e}pid=1 uid=0 auid=1000 ses=1 msg='op=destroy kind=server fp=SHA256:ab:cd direction=? spid=1 suid=0  exe=\"/usr/sbin/sshd\" hostname=? addr=? terminal=? res=success'",
    "add-user": "type=ADD_USER {e}pid=1 uid=0 auid=1000 ses=1 msg='op=adding user id=1001 exe=\"/usr/sbin/useradd\" hostname=? addr=? terminal=pts/0 res=success'",
    "role-assign": "type=ROLE_ASSIGN {e}pid=1 uid=0 auid=1000 ses=1 msg='op=semanage-login acct=\"bob\" old-seuser=? old-role=? old-range=? new-seuser=user_u new-role=user_r new-range=s0 exe=\"/usr/bin/semanage\" hostname=? addr=? terminal=pts/0 res=success'",
    "system-boot": "type=SYSTEM_BOOT {e}pid=1 uid=0 auid=4294967295 ses=4294967295 msg=' comm=\"systemd-update-utmp\" exe=\"/usr/lib/systemd/systemd-update-utmp\" hostname=? addr=? terminal=? res=success'",
    "system-shutdown": "type=SYSTEM_SHUTDOWN {e}pid=1 uid=0 auid=4294967295 ses=4294967295 msg=' comm=\"systemd-update-utmp\" exe=\"/usr/lib/systemd/systemd-update-utmp\" hostname=? addr=? terminal=? res=success'",
    "unknown-type": "type=UNKNOWN[1499] {e}foo=bar baz=\"q\"",
    "numeric-type": "type=2500 {e}x=1",
    "resp-anomaly": "type=RESP_ACCT_LOCK {e}pid=1 uid=0 auid=0 ses=1 msg='op=lock acct=\"bob\" res=success'",
    "dm-ctrl": "type=DM_CTRL {e}module=integrity op=ctr ppid=1 pid=2 auid=0 uid=0 gid=0 ses=1 dev=254:2 error_msg='success' res=1",
}
for name, tmpl in singles.items():
    n += 1
    seeds["one-" + name] = [tmpl.format(e=ts(n))]

# node= prefix and an interleaved two-node event
n += 1
seeds["node-interleave"] = [
    "node=alpha " + l for l in syscall_event(n, "2")[:3]
] + ["node=beta " + l for l in syscall_event(n, "2")[:3]] + [
    "node=alpha type=EOE " + ts(n), "node=beta type=EOE " + ts(n)]

# Out of order and unterminated events
n += 1
a = syscall_event(n, "2")
b = syscall_event(n + 1, "59")
seeds["interleave"] = [a[0], b[0], a[1], b[1], a[2], b[2], a[3]]

# Login session, for aulast
lines = []
for i in range(4):
    n += 1
    lines.append("type=LOGIN %spid=%d uid=0 subj=unconfined old-auid=4294967295 auid=%d tty=(none) old-ses=4294967295 ses=%d res=1" % (ts(n), 10 + i, 1000 + i, 10 + i))
    n += 1
    lines.append("type=USER_START %spid=%d uid=0 auid=%d ses=%d msg='op=PAM:session_open acct=\"u%d\" exe=\"/usr/sbin/sshd\" hostname=h addr=10.0.0.%d terminal=ssh res=success'" % (ts(n), 10 + i, 1000 + i, 10 + i, i, i))
    n += 1
    lines.append("type=USER_LOGIN %spid=%d uid=0 auid=%d ses=%d msg='op=login id=%d exe=\"/usr/sbin/sshd\" hostname=h addr=10.0.0.%d terminal=/dev/pts/%d res=success'" % (ts(n), 10 + i, 1000 + i, 10 + i, 1000 + i, i, i))
for i in range(4):
    n += 1
    lines.append("type=USER_END %spid=%d uid=0 auid=%d ses=%d msg='op=PAM:session_close acct=\"u%d\" exe=\"/usr/sbin/sshd\" hostname=h addr=10.0.0.%d terminal=ssh res=success'" % (ts(n), 10 + i, 1000 + i, 10 + i, i, i))
n += 1
lines.append("type=SYSTEM_BOOT " + ts(n) + "pid=1 uid=0 auid=4294967295 ses=4294967295 msg=' comm=\"systemd-update-utmp\" exe=\"/x\" hostname=? addr=? terminal=? res=success'")
n += 1
lines.append("type=USER_LOGIN " + ts(n) + "pid=99 uid=0 auid=4294967295 ses=4294967295 msg='op=login acct=\"bad\" exe=\"/usr/sbin/sshd\" hostname=? addr=6.6.6.6 terminal=ssh res=failed'")
seeds["aulast-sessions"] = lines

for name, ls in seeds.items():
    with open(os.path.join(out, name + ".log"), "w", encoding="latin-1") as f:
        f.write("\n".join(ls) + "\n")
print("wrote %d seeds to %s" % (len(seeds), out))
