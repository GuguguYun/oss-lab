#!/usr/bin/env python3
"""Print a stable manifest of a directory tree: one line per entry with type,
mode, owner, size, mtime (ns), hard-link group, symlink target, sha256 and
xattrs (ACLs are system.posix_acl_* xattrs, so they are included).

usage: manifest.py DIR [--no-mtime-dirs] [--blocks] [--atime]
"""
import hashlib
import os
import stat
import sys


def main():
    root = sys.argv[1]
    no_dir_mtime = '--no-mtime-dirs' in sys.argv
    blocks = '--blocks' in sys.argv
    atime = '--atime' in sys.argv
    if not os.path.lexists(root):
        print('<missing>')
        return
    groups = {}
    rows = []
    for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
        dirnames.sort()
        names = sorted(dirnames + filenames)
        for name in names:
            path = os.path.join(dirpath, name)
            rel = os.path.relpath(path, root)
            st = os.lstat(path)
            mode = st.st_mode
            t = ('d' if stat.S_ISDIR(mode) else 'f' if stat.S_ISREG(mode) else
                 'l' if stat.S_ISLNK(mode) else 'c' if stat.S_ISCHR(mode) else
                 'b' if stat.S_ISBLK(mode) else 'p' if stat.S_ISFIFO(mode) else
                 's' if stat.S_ISSOCK(mode) else '?')
            f = [repr(rel), t, '%o' % stat.S_IMODE(mode), str(st.st_uid), str(st.st_gid)]
            if t == 'f':
                f.append(str(st.st_size))
                key = (st.st_dev, st.st_ino)
                if st.st_nlink > 1:
                    groups.setdefault(key, rel)
                    f.append('hl=' + repr(groups[key]) + '/n%d' % st.st_nlink)
                h = hashlib.sha256()
                try:
                    with open(path, 'rb') as fh:
                        for chunk in iter(lambda: fh.read(1 << 20), b''):
                            h.update(chunk)
                    f.append(h.hexdigest()[:16])
                except OSError as e:
                    f.append('read-error:%s' % e.errno)
                if blocks:
                    f.append('blk=%d' % st.st_blocks)
            elif t == 'l':
                f.append('-> ' + repr(os.readlink(path)))
            elif t in 'cb':
                f.append('rdev=%d,%d' % (os.major(st.st_rdev), os.minor(st.st_rdev)))
            if not (t == 'd' and no_dir_mtime):
                f.append('mt=%d' % st.st_mtime_ns)
            if atime and t == 'f':
                f.append('at=%d' % st.st_atime_ns)
            try:
                xs = sorted(os.listxattr(path, follow_symlinks=False))
                for x in xs:
                    try:
                        v = os.getxattr(path, x, follow_symlinks=False)
                        f.append('x:%s=%s' % (x, hashlib.sha256(v).hexdigest()[:12]))
                    except OSError as e:
                        f.append('x:%s=err%d' % (x, e.errno))
            except OSError:
                pass
            rows.append('\t'.join(f))
    for r in rows:
        print(r)


main()
