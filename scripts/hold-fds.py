#!/usr/bin/env python3
"""Open COUNT file descriptors (one /dev/null, the rest pipe ends) and sleep."""
import os
import resource
import sys
import time

count = int(sys.argv[1])
want = count + 64
soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
if hard < want:
    hard = want                      # needs root
resource.setrlimit(resource.RLIMIT_NOFILE, (want, hard))

fds = []
while len(fds) < count:
    if len(fds) % 2:
        fds.extend(os.pipe())
    else:
        fds.append(os.open("/dev/null", os.O_RDONLY))
print("ready", flush=True)
time.sleep(3600)
