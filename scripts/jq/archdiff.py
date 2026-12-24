#!/usr/bin/env python3
"""usage: archdiff.py <cases.json> <native.jsonl> <cross.jsonl> <details-out> > summary.md

Lists every sub-case whose output differs between a native amd64 build and
a build for another architecture (exact text), and cases that crashed or
timed out only on one of them.
"""
import collections
import json
import sys

sys.path.insert(0, __import__('os').path.dirname(__file__))
from compare import load, split_out  # noqa: E402


def main():
    doc = json.load(open(sys.argv[1]))
    cases = {c['id']: c for c in doc['cases']}
    a, b = load(sys.argv[2]), load(sys.argv[3])
    det = open(sys.argv[4], 'w')
    cnt = collections.Counter()
    print('## expressions: cross build vs native amd64\n')
    only = []
    for cid, c in cases.items():
        ra, rb = a.get(cid), b.get(cid)
        if ra is None or rb is None:
            continue
        if (ra['timeout'], ra['rc'] if ra['rc'] < 0 else 0) != (rb['timeout'], rb['rc'] if rb['rc'] < 0 else 0) \
                and not (ra['trunc'] and rb['trunc']):
            only.append('%s native(rc=%s,timeout=%s,trunc=%s) cross(rc=%s,timeout=%s,trunc=%s)' % (
                cid, ra['rc'], ra['timeout'], ra['trunc'], rb['rc'], rb['timeout'], rb['trunc']))
        sa, sb = split_out(ra), split_out(rb)
        if sa is None or sb is None:
            if (sa is None) != (sb is None):
                cnt[(cid, 'runs only on one')] += 1
            continue
        for key in set(sa) | set(sb):
            va, vb = sa.get(key), sb.get(key)
            if va != vb:
                if (va and va[-1:] == ['<<TRUNC>>']) or (vb and vb[-1:] == ['<<TRUNC>>']):
                    continue
                i, k = key
                e = c['exprs'][k] if k < len(c['exprs']) else '?'
                cnt[(cid, e)] += 1
                src = doc['nums'] if cid.startswith('num:') else doc['inputs']
                inp = '(-n)' if c['inputs'] is None else (src[i] if i < len(src) else '?')
                det.write('%s | %s | in=%s\n  native: %s\n  cross:  %s\n' % (cid, e, inp, va, vb))
    for (cid, e), n in sorted(cnt.items(), key=lambda x: -x[1]):
        print('- `%s` `%s`: %d inputs' % (cid, e[:100], n))
    if not cnt:
        print('no output differences')
    print('\n### crash / timeout on one side only\n')
    for o in only[:80]:
        print('- ' + o)
    if not only:
        print('none')
    det.close()


if __name__ == '__main__':
    main()
