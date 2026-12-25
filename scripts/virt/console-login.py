#!/usr/bin/env python3
# Log in on a libvirt VM's serial console and report what happened.
#   console-login.py <domain> <user> <password> <timeout-seconds>
# Prints one RESULT line:
#   RESULT ok <whoami output>      password accepted, shell works
#   RESULT expired                 password accepted, change forced (expire)
#   RESULT incorrect               every attempt got "Login incorrect"
#   RESULT timeout <last output>
import re
import sys
import time

import pexpect

dom, user, password, timeout = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
deadline = time.time() + timeout
child = pexpect.spawn("virsh", ["-c", "qemu:///system", "console", "--force", dom],
                      encoding="utf-8", codec_errors="replace", timeout=20)
child.logfile_read = open("/tmp/console-%s.log" % dom, "a")
incorrect = 0
last = ""

while time.time() < deadline:
    child.sendline("")
    i = child.expect([r"login: ?$", r"[Pp]assword: ?$", pexpect.TIMEOUT, pexpect.EOF], timeout=20)
    last = (child.before or "")[-200:]
    if i == 3:
        print("RESULT eof", repr(last))
        sys.exit(0)
    if i == 2:
        continue
    if i == 1:
        child.sendline("")  # stray password prompt, reset
        continue
    child.sendline(user)
    if child.expect([r"[Pp]assword: ?$", pexpect.TIMEOUT], timeout=20) != 0:
        continue
    child.sendline(password)
    j = child.expect([
        r"Login incorrect",
        r"(required to change your password|[Cc]urrent password|New password|password has expired)",
        r"[$#] ?$",
        pexpect.TIMEOUT,
    ], timeout=40)
    if j == 0:
        incorrect += 1
        time.sleep(10)  # cloud-init may not have set the password yet
        continue
    if j == 1:
        print("RESULT expired")
        sys.exit(0)
    if j == 2:
        child.sendline("echo WHO-$(id -un)-END; sudo -n true && echo SUDO-OK")
        child.expect([r"WHO-(\S+)-END\r?\n", pexpect.TIMEOUT], timeout=20)
        who = child.match.group(1) if child.match and child.match is not pexpect.TIMEOUT else "?"
        k = child.expect([r"SUDO-OK", r"[$#] ?$", pexpect.TIMEOUT], timeout=10)
        print("RESULT ok %s sudo=%s" % (who, "yes" if k == 0 else "no"))
        child.sendline("exit")
        sys.exit(0)
print("RESULT %s %r" % ("incorrect" if incorrect else "timeout", last))
