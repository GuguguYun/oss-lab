#!/usr/bin/env python3
"""Deterministic test trees for rsync-explore.sh.

usage: gen.py KIND DIR [ARGS...]
  tree DIR NFILES SEED      nested dirs, varied sizes/modes, symlinks, odd names
  hlinks DIR NGROUPS SEED   hard-link groups of 2..40 links across dirs
  sparse DIR                files with holes
  names DIR                 long paths, 255-byte names, control chars, bad UTF-8
  big FILE MB SEED          one large random file
  mutate DIR SEED           change some files in place (content, size, mtime, mode)
"""
import os
import random
import sys

T0 = 1700000000


def wfile(path, data, mode=0o644, mtime=None):
    os.makedirs(os.path.dirname(path) or '.', exist_ok=True)
    with open(path, 'wb') as f:
        f.write(data)
    os.chmod(path, mode)
    if mtime is not None:
        os.utime(path, ns=(mtime, mtime))


def rbytes(r, n):
    return bytes(r.getrandbits(8) for _ in range(n)) if n < 4096 else r.randbytes(n)


def tree(d, n, seed):
    r = random.Random(seed)
    dirs = ['.']
    for i in range(max(1, n // 15)):
        parent = r.choice(dirs)
        nd = os.path.join(parent, 'd%03d' % i)
        dirs.append(nd)
        os.makedirs(os.path.join(d, nd), exist_ok=True)
    os.makedirs(os.path.join(d, 'empty', 'deeper'), exist_ok=True)
    odd = ['sp ace', 'tab\tname', 'uni-é中', '-dash', '~tilde', 'q"uote', "a'pos", 'star*', 'back\\slash', 'nl\nname']
    files = []
    for i in range(n):
        dd = r.choice(dirs)
        name = 'f%05d' % i
        if i < len(odd):
            name = odd[i]
        size = r.choice([0, 1, 100, 511, 512, 4095, 4096, 4097, 65536, r.randint(0, 200000)])
        mode = r.choice([0o644, 0o644, 0o600, 0o755, 0o444, 0o640, 0o700])
        p = os.path.join(d, dd, name)
        wfile(p, rbytes(r, size), mode, (T0 + r.randint(0, 10 ** 7)) * 10 ** 9 + r.randint(0, 10 ** 9 - 1))
        files.append(os.path.join(dd, name))
    # symlinks
    for i in range(min(50, n // 10)):
        dd = r.choice(dirs)
        tgt = r.choice([
            os.path.relpath(os.path.join(d, r.choice(files)), os.path.join(d, dd)),
            'missing-%d' % i,
            '/etc/hostname',
            '../' * 5 + 'outside',
            '.',
        ])
        try:
            os.symlink(tgt, os.path.join(d, dd, 'ln%03d' % i))
        except FileExistsError:
            pass
    for i, dd in enumerate(dirs):
        os.utime(os.path.join(d, dd), ns=((T0 + i) * 10 ** 9,) * 2)


def hlinks(d, ngroups, seed):
    r = random.Random(seed)
    dirs = ['h%02d' % i for i in range(20)] + ['h00/s%02d' % i for i in range(5)]
    for dd in dirs:
        os.makedirs(os.path.join(d, dd), exist_ok=True)
    for g in range(ngroups):
        k = r.choice([2, 2, 3, 5, 8, 13, 40])
        first = os.path.join(d, r.choice(dirs), 'g%04d_0' % g)
        wfile(first, rbytes(r, r.choice([0, 10, 5000, 70000])), 0o644, (T0 + g) * 10 ** 9)
        for j in range(1, k):
            os.link(first, os.path.join(d, r.choice(dirs), 'g%04d_%d' % (g, j)))
    # plain files interleaved
    for i in range(ngroups):
        wfile(os.path.join(d, r.choice(dirs), 'plain%04d' % i), rbytes(r, 100), 0o644, (T0 + i) * 10 ** 9)


def sparse(d):
    os.makedirs(d, exist_ok=True)
    specs = {
        'hole-start': [(8 << 20, b'x' * 4096)],
        'hole-end': [(0, b'y' * 4096), ((16 << 20) - 1, b'\0')],
        'holes-mid': [(0, b'a' * 100), (3 << 20, b'b' * 70000), (9 << 20, b'c' * 10)],
        'all-hole': [((32 << 20) - 1, b'\0')],
        'zeros-written': [(0, b'\0' * (2 << 20))],
        'odd-tail': [(1 << 20, b'z' * 1), ((5 << 20) + 123, b'q' * 3)],
    }
    for name, writes in specs.items():
        p = os.path.join(d, name)
        with open(p, 'wb') as f:
            for off, data in writes:
                f.seek(off)
                f.write(data)
        os.utime(p, ns=(T0 * 10 ** 9,) * 2)


def names(d):
    os.makedirs(d, exist_ok=True)
    # 255-byte names
    for c in 'abc':
        wfile(os.path.join(d, c * 255), b'long name')
    # deep path close to PATH_MAX (4096)
    p = d
    depth = 0
    while len(p) + 210 < 3900:
        p = os.path.join(p, ('n%02d' % depth) + 'x' * 196)
        depth += 1
    os.makedirs(p, exist_ok=True)
    wfile(os.path.join(p, 'deepfile'), b'deep')
    # control chars and invalid UTF-8 (bytes names)
    bd = os.fsencode(d)
    for raw in [b'ctl\x01\x1b[31mred', b'bad\xff\xfeutf8', b'latin1-\xe9t\xe9', b'nl\nin\nname', b'trail ', b'#hash', b'%percent%s']:
        with open(os.path.join(bd, raw), 'wb') as f:
            f.write(raw)


def big(path, mb, seed):
    r = random.Random(seed)
    with open(path, 'wb') as f:
        for _ in range(mb):
            f.write(r.randbytes(1 << 20))
    os.utime(path, ns=(T0 * 10 ** 9,) * 2)


def mutate(d, seed):
    r = random.Random(seed)
    allf = []
    for dp, dn, fn in os.walk(d):
        dn.sort()
        for n in sorted(fn):
            p = os.path.join(dp, n)
            if os.path.isfile(p) and not os.path.islink(p):
                allf.append(p)
    for p in r.sample(allf, max(1, len(allf) // 10)):
        what = r.choice(['content-same-size', 'grow', 'shrink', 'mtime', 'mode', 'content-keep-mtime'])
        st = os.stat(p)
        if what in ('content-same-size', 'content-keep-mtime'):
            data = bytearray(open(p, 'rb').read())
            if data:
                i = r.randrange(len(data))
                data[i] ^= 0xff
            with open(p, 'wb') as f:
                f.write(data)
            if what == 'content-keep-mtime':
                os.utime(p, ns=(st.st_atime_ns, st.st_mtime_ns))
            else:
                os.utime(p, ns=(st.st_atime_ns, st.st_mtime_ns + 10 ** 9))
        elif what == 'grow':
            with open(p, 'ab') as f:
                f.write(r.randbytes(r.randint(1, 70000)))
        elif what == 'shrink':
            os.truncate(p, st.st_size // 2)
        elif what == 'mtime':
            os.utime(p, ns=(st.st_atime_ns, st.st_mtime_ns + 7 * 10 ** 9))
        elif what == 'mode':
            os.chmod(p, st.st_mode ^ 0o011)


def fix_times(d):
    """Give every directory and symlink a fixed mtime, bottom-up, so two runs
    of the generator produce byte- and time-identical trees."""
    i = 0
    for dp, dn, fn in os.walk(d, topdown=False):
        for n in sorted(fn + dn):
            p = os.path.join(dp, n)
            if os.path.islink(p):
                i += 1
                os.utime(p, ns=((T0 + 5000 + i) * 10 ** 9,) * 2, follow_symlinks=False)
        i += 1
        os.utime(dp, ns=((T0 + 9000 + i) * 10 ** 9,) * 2)


kind = sys.argv[1]
if kind == 'tree':
    tree(sys.argv[2], int(sys.argv[3]), int(sys.argv[4]))
elif kind == 'hlinks':
    hlinks(sys.argv[2], int(sys.argv[3]), int(sys.argv[4]))
elif kind == 'sparse':
    sparse(sys.argv[2])
elif kind == 'names':
    names(sys.argv[2])
elif kind == 'big':
    big(sys.argv[2], int(sys.argv[3]), int(sys.argv[4]))
elif kind == 'mutate':
    mutate(sys.argv[2], int(sys.argv[3]))
else:
    sys.exit('unknown kind ' + kind)
if kind in ('tree', 'hlinks', 'names', 'sparse', 'mutate'):
    fix_times(sys.argv[2])
