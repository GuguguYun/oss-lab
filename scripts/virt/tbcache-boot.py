#!/usr/bin/env python3
# Start a libvirt domain and time how long until "login:" shows on its
# serial console.   tbcache-boot.py <domain> <timeout>
import sys
import time

import pexpect

dom, timeout = sys.argv[1], int(sys.argv[2])
child = pexpect.spawn("virsh", ["-c", "qemu:///system", "start", "--console", dom],
                      encoding="utf-8", codec_errors="replace", timeout=timeout)
t0 = time.time()
i = child.expect([r"login: ?", pexpect.TIMEOUT, pexpect.EOF])
dt = time.time() - t0
print("BOOT %s %.1f" % (["ok", "timeout", "eof"][i], dt))
