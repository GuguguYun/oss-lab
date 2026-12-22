#!/usr/bin/env python3
"""compare.py RESULTS_DIR LABEL_A LABEL_B [LABEL_SAN]
Writes a markdown summary to stdout: per scenario/tag, differences in exit
code, manifest and stdout between A and B, plus every sanitizer log found
under LABEL_SAN (default: all labels). Full diffs go to RESULTS_DIR/diffs.txt.
"""
import difflib
import glob
import os
import sys

root, a, b = sys.argv[1:4]
san = sys.argv[4:] or sorted(os.listdir(root))
out = open(os.path.join(root, 'diffs.txt'), 'w')


def rd(p):
    try:
        with open(p, 'rb') as f:
            return f.read().decode('utf-8', 'backslashreplace')
    except OSError:
        return None


rows = []
for sc in sorted(os.listdir(os.path.join(root, a))):
    da, db = os.path.join(root, a, sc), os.path.join(root, b, sc)
    if not os.path.isdir(da):
        continue
    tags = sorted({f.rsplit('.', 1)[0] for f in os.listdir(da) if f.endswith(('.rc', '.man'))})
    for t in tags:
        for ext in ('rc', 'man', 'out'):
            x, y = rd(os.path.join(da, t + '.' + ext)), rd(os.path.join(db, t + '.' + ext))
            if x != y:
                ndiff = 0
                if x is not None and y is not None:
                    d = list(difflib.unified_diff(y.splitlines(), x.splitlines(), '%s/%s/%s.%s' % (b, sc, t, ext), '%s/%s/%s.%s' % (a, sc, t, ext), lineterm='', n=1))
                    ndiff = sum(1 for l in d if l[:1] in '+-' and not l.startswith(('+++', '---')))
                    out.write('\n'.join(d[:400]) + '\n')
                    if ext == 'rc':
                        ea, eb = rd(os.path.join(da, t + '.err')), rd(os.path.join(db, t + '.err'))
                        out.write('--- stderr %s:\n%s\n--- stderr %s:\n%s\n' % (a, (ea or '')[:3000], b, (eb or '')[:3000]))
                rows.append('| %s | %s | %s | %s | %s |' % (sc, t, ext, (x or '').strip()[:20] if ext == 'rc' else ndiff, (y or '').strip()[:20] if ext == 'rc' else ''))
print('### %s vs %s: differing results' % (a, b))
print('| scenario | tag | file | %s | %s |' % (a, b))
print('|---|---|---|---|---|')
for r in rows:
    print(r)
print()
print('### sanitizer reports')
for lab in san:
    for p in sorted(glob.glob(os.path.join(root, lab, '*', 'asan.*')) + glob.glob(os.path.join(root, lab, '*', 'ubsan.*'))):
        txt = rd(p) or ''
        first = [l for l in txt.splitlines() if 'ERROR' in l or 'runtime error' in l][:3]
        print('- `%s`: %s' % (os.path.relpath(p, root), ' / '.join(first)[:400]))
        out.write('==== %s\n%s\n' % (p, txt[:6000]))
print()
print('### timeouts (rc 124) and signals (rc >= 128)')
for lab in sorted(os.listdir(root)):
    for p in sorted(glob.glob(os.path.join(root, lab, '*', '*.rc'))):
        v = (rd(p) or '').strip()
        if v.isdigit() and (int(v) == 124 or int(v) >= 128):
            print('- `%s` rc=%s' % (os.path.relpath(p, root), v))
