#!/usr/bin/env python3
"""Create many btrfs subvolumes or snapshots fast (ioctls, one process).

usage:
  btrfs-subvols.py create <parent dir> <n>          n subvolumes v000000.. in <parent dir>
  btrfs-subvols.py nested <parent dir> <n>          a chain of n subvolumes, each inside the previous
  btrfs-subvols.py snapmany <subvol> <dir> <n> [first]  read-only snapshots first..n-1 of <subvol>
  btrfs-subvols.py snapchain <subvol> <dir> <n>     n read-only snapshots, one small file
                                                    written into <subvol> before each
  btrfs-subvols.py reflink <file> <n>               4 KiB of data at offset 0 of a new <file>,
                                                    cloned to n more offsets of the same file
                                                    (one data extent with n + 1 references)
"""
import fcntl
import os
import struct
import sys

IOC_SNAP_CREATE_V2 = 0x50009417
IOC_SUBVOL_CREATE_V2 = 0x50009418
FICLONERANGE = 0x4020940D
SUBVOL_RDONLY = 1 << 1


def vol_args(fd, flags, name):
    return bytearray(struct.pack("=qQQ32s4040s", fd, 0, flags, b"", name.encode()))


def main():
    mode = sys.argv[1]
    if mode == "create":
        parent, n = sys.argv[2], int(sys.argv[3])
        pfd = os.open(parent, os.O_RDONLY | os.O_DIRECTORY)
        for i in range(n):
            fcntl.ioctl(pfd, IOC_SUBVOL_CREATE_V2, vol_args(0, 0, "v%06d" % i), True)
        return
    if mode == "nested":
        fd, n = os.open(sys.argv[2], os.O_RDONLY | os.O_DIRECTORY), int(sys.argv[3])
        for _ in range(n):
            fcntl.ioctl(fd, IOC_SUBVOL_CREATE_V2, vol_args(0, 0, "v"), True)
            nfd = os.open("v", os.O_RDONLY | os.O_DIRECTORY, dir_fd=fd)
            os.close(fd)
            fd = nfd
        return
    if mode == "reflink":
        path, n = sys.argv[2], int(sys.argv[3])
        fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_EXCL, 0o644)
        # bigger than max_inline, so a regular extent; random, so no compression
        os.write(fd, os.urandom(4096))
        os.fsync(fd)
        for i in range(n):
            # struct file_clone_range; a hole between clones keeps them separate items
            fcntl.ioctl(fd, FICLONERANGE, struct.pack("=qQQQ", fd, 0, 4096, (i + 1) * 8192))
        os.close(fd)
        return
    src, dest, n = sys.argv[2], sys.argv[3], int(sys.argv[4])
    first = int(sys.argv[5]) if len(sys.argv) > 5 else 0
    sfd = os.open(src, os.O_RDONLY | os.O_DIRECTORY)
    dfd = os.open(dest, os.O_RDONLY | os.O_DIRECTORY)
    for i in range(first, n):
        if mode == "snapchain":
            fd = os.open("c%06d" % i, os.O_WRONLY | os.O_CREAT, 0o644, dir_fd=sfd)
            os.write(fd, b"change %d\n" % i)
            os.close(fd)
        fcntl.ioctl(dfd, IOC_SNAP_CREATE_V2, vol_args(sfd, SUBVOL_RDONLY, "snap%06d" % i), True)


if __name__ == "__main__":
    main()
