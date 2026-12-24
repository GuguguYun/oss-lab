#!/usr/bin/env python3
"""O_DIRECT I/O through a mergerfs mount.

  odirect.py <dir> <iterations>

Opens a file in <dir> with O_DIRECT, writes one page from a page-aligned
buffer at a page-aligned offset, reads it back into a page-aligned buffer,
<iterations> times (fresh open each time), and prints counts:
  write_ok write_einval write_other read_ok read_einval read_other mismatch
"""
import ctypes
import errno
import mmap
import os
import sys

libc = ctypes.CDLL(None, use_errno=True)
libc.pread.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_long]
libc.pread.restype = ctypes.c_ssize_t


def main():
    d, n = sys.argv[1], int(sys.argv[2])
    page = mmap.PAGESIZE
    c = dict(write_ok=0, write_einval=0, write_other=0, read_ok=0, read_einval=0, read_other=0, mismatch=0)
    first = {}
    wbuf = mmap.mmap(-1, page)
    rbuf = mmap.mmap(-1, page)
    rptr = ctypes.addressof(ctypes.c_char.from_buffer(rbuf))
    for i in range(n):
        pattern = (b"%08d" % i) * (page // 8)
        wbuf.seek(0)
        wbuf.write(pattern)
        off = (i % 256) * page
        fd = os.open(os.path.join(d, "odirect.bin"), os.O_RDWR | os.O_CREAT | os.O_DIRECT, 0o644)
        try:
            try:
                w = os.pwrite(fd, wbuf, off)
                c["write_ok" if w == page else "write_other"] += 1
            except OSError as e:
                k = "write_einval" if e.errno == errno.EINVAL else "write_other"
                c[k] += 1
                first.setdefault(k, errno.errorcode.get(e.errno, e.errno))
                continue
            ctypes.set_errno(0)
            r = libc.pread(fd, ctypes.c_void_p(rptr), page, off)
            if r < 0:
                e = ctypes.get_errno()
                k = "read_einval" if e == errno.EINVAL else "read_other"
                c[k] += 1
                first.setdefault(k, errno.errorcode.get(e, e))
                continue
            c["read_ok" if r == page else "read_other"] += 1
            if rbuf[:page] != pattern:
                c["mismatch"] += 1
        finally:
            os.close(fd)
    print(" ".join("%s=%d" % kv for kv in c.items()), first if first else "")


if __name__ == "__main__":
    main()
