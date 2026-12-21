#!/usr/bin/env python3
"""Generate source trees for the btrfs-progs scale tests.

usage: btrfs-gen.py <mode> <n> <dir>

modes:
  files      n files of 64 bytes, 1000 per directory
  flat       n files of 64 bytes in one directory
  hardlinks  n/2 files in a/, each hard linked once more into b/ (n names)
  manylinks  one file with n hard links in one directory
  spreadlinks one file, then n directories with one hard link to it each
  deep       n nested directories (one level each), one file at the bottom
  xattrs     n files of 64 bytes, each with two user xattrs, 1000 per directory
  data       n files of 8 KiB compressible text, 1000 per directory
  4k         n files of 4 KiB (one data block, not inlined), 1000 per directory
  subvols    n directories under s/, one file in each (for --subvol / subvolume tests)
  flagdirs   n files, 1000 per directory (same as files; the caller adds --inode-flags)
"""
import os
import sys

PAYLOAD = b"x" * 64
TEXT = (b"the quick brown fox jumps over the lazy dog %08d\n" * 160)[:8192]


def write(dirfd, name, data=PAYLOAD):
    fd = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644, dir_fd=dirfd)
    os.write(fd, data)
    os.close(fd)


def chunked(root, n, per, make):
    for i in range(n):
        if i % per == 0:
            d = os.path.join(root, "d%05d" % (i // per))
            os.mkdir(d)
            if i:
                os.close(dfd)
            dfd = os.open(d, os.O_RDONLY | os.O_DIRECTORY)
        make(dfd, i)
    if n:
        os.close(dfd)


def main():
    mode, n, root = sys.argv[1], int(sys.argv[2]), sys.argv[3]
    os.makedirs(root, exist_ok=True)
    rfd = os.open(root, os.O_RDONLY | os.O_DIRECTORY)

    if mode in ("files", "flagdirs"):
        chunked(root, n, 1000, lambda dfd, i: write(dfd, "f%07d" % i))
    elif mode == "flat":
        for i in range(n):
            write(rfd, "f%07d" % i)
    elif mode == "hardlinks":
        os.mkdir("a", dir_fd=rfd)
        os.mkdir("b", dir_fd=rfd)
        afd = os.open("a", os.O_RDONLY | os.O_DIRECTORY, dir_fd=rfd)
        bfd = os.open("b", os.O_RDONLY | os.O_DIRECTORY, dir_fd=rfd)
        for i in range(n // 2):
            write(afd, "f%07d" % i)
            os.link("f%07d" % i, "l%07d" % i, src_dir_fd=afd, dst_dir_fd=bfd)
    elif mode == "manylinks":
        write(rfd, "target")
        for i in range(n):
            os.link("target", "l%07d" % i, src_dir_fd=rfd, dst_dir_fd=rfd)
    elif mode == "spreadlinks":
        write(rfd, "target")
        for i in range(n):
            name = "d%07d" % i
            os.mkdir(name, dir_fd=rfd)
            dfd = os.open(name, os.O_RDONLY | os.O_DIRECTORY, dir_fd=rfd)
            os.link("target", "l", src_dir_fd=rfd, dst_dir_fd=dfd)
            os.close(dfd)
    elif mode == "deep":
        fd = os.dup(rfd)
        for _ in range(n):
            os.mkdir("d", dir_fd=fd)
            nfd = os.open("d", os.O_RDONLY | os.O_DIRECTORY, dir_fd=fd)
            os.close(fd)
            fd = nfd
        write(fd, "bottom")
        os.close(fd)
    elif mode == "xattrs":
        def make(dfd, i):
            name = "f%07d" % i
            write(dfd, name)
            fd = os.open(name, os.O_RDONLY, dir_fd=dfd)
            os.setxattr(fd, "user.a", b"%032d" % i)
            os.setxattr(fd, "user.bb", b"value-%d" % i)
            os.close(fd)
        chunked(root, n, 1000, make)
    elif mode == "data":
        chunked(root, n, 1000, lambda dfd, i: write(dfd, "f%07d" % i, TEXT))
    elif mode == "4k":
        chunked(root, n, 1000, lambda dfd, i: write(dfd, "f%07d" % i, (b"%07d" % i) * 585 + b"x"))
    elif mode == "subvols":
        os.mkdir("s", dir_fd=rfd)
        sfd = os.open("s", os.O_RDONLY | os.O_DIRECTORY, dir_fd=rfd)
        for i in range(n):
            os.mkdir("%06d" % i, dir_fd=sfd)
            dfd = os.open("%06d" % i, os.O_RDONLY | os.O_DIRECTORY, dir_fd=sfd)
            write(dfd, "f")
            os.close(dfd)
    else:
        sys.exit("unknown mode " + mode)


if __name__ == "__main__":
    main()
