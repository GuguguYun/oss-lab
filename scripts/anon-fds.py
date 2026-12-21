#!/usr/bin/env python3
"""Hold a signalfd with an empty mask and an io_uring fd; print "pid sfd ringfd" and sleep."""
import ctypes
import os
import time

libc = ctypes.CDLL(None, use_errno=True)
mask = (ctypes.c_ubyte * 128)()            # empty sigset_t
sfd = libc.signalfd(-1, mask, 0)
params = (ctypes.c_ubyte * 120)()          # struct io_uring_params
ring = libc.syscall(425, 4, params)        # io_uring_setup(4, &params)
print(os.getpid(), sfd, ring, flush=True)
time.sleep(3600)
