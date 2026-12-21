#!/usr/bin/env python3
"""Trees for scripts/libfuse-scale.sh, made directly on the backing directory.

  libfuse-gen.py flat <dir> <n>        n empty files f0000000.. in <dir>
  libfuse-gen.py chain <dir> <depth>   <dir>/d/d/.../d, depth levels, a file "leaf" at the bottom
  libfuse-gen.py walk <dir> <depth>    open d/d/... one level at a time (O_PATH), then stat
                                       "leaf"; prints the depth reached and the errno if any

The chain is built and walked with directory file descriptors, so depths with
paths longer than PATH_MAX work on the backing filesystem.
"""
import errno
import os
import sys


def flat(d, n):
    os.makedirs(d, exist_ok=True)
    fd = os.open(d, os.O_DIRECTORY)
    for i in range(n):
        os.close(os.open("f%07d" % i, os.O_CREAT | os.O_WRONLY, 0o644, dir_fd=fd))
    os.close(fd)


def chain(d, depth):
    os.makedirs(d, exist_ok=True)
    fd = os.open(d, os.O_DIRECTORY)
    for _ in range(depth):
        os.mkdir("d", dir_fd=fd)
        nfd = os.open("d", os.O_DIRECTORY, dir_fd=fd)
        os.close(fd)
        fd = nfd
    os.close(os.open("leaf", os.O_CREAT | os.O_WRONLY, 0o644, dir_fd=fd))
    os.close(fd)


def walk(d, depth):
    fd = os.open(d, os.O_PATH | os.O_DIRECTORY)
    reached = 0
    try:
        for _ in range(depth):
            nfd = os.open("d", os.O_PATH | os.O_DIRECTORY, dir_fd=fd)
            os.close(fd)
            fd = nfd
            reached += 1
        os.stat("leaf", dir_fd=fd, follow_symlinks=False)
    except OSError as e:
        print("%d %s" % (reached, errno.errorcode.get(e.errno, e.errno)))
        return 1
    finally:
        os.close(fd)
    print("%d ok" % reached)
    return 0


def main():
    cmd, d = sys.argv[1], sys.argv[2]
    if cmd == "flat":
        flat(d, int(sys.argv[3]))
    elif cmd == "chain":
        chain(d, int(sys.argv[3]))
    elif cmd == "walk":
        return walk(d, int(sys.argv[3]))
    else:
        sys.exit(__doc__)
    return 0


if __name__ == "__main__":
    sys.exit(main())
