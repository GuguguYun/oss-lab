#!/usr/bin/env python3
"""Compare run.py results.

usage: compare.py <cases.json> <resdir> <details-out> > summary.md

resdir holds <impl>.jsonl for jq-asan, jq-master, jq-182, jq-171, gojq, jaq
(missing ones are skipped).
"""
import collections
import json
import os
import re
import sys

MARK = re.compile(r'^"<<C:(\d+)>>"$')


def load(path):
    d = {}
    if not os.path.exists(path):
        return None
    for line in open(path):
        r = json.loads(line)
        d[r['id']] = r
    return d


def split_out(r):
    """-> {(input_idx, k): [lines]} or None if the program did not run."""
    if r is None:
        return None
    if r['rc'] != 0 and not r['out'] and not r['timeout']:
        return None
    res = collections.OrderedDict()
    idx = -1
    cur = None
    for line in r['out'].split('\n'):
        if line == '':
            continue
        m = MARK.match(line)
        if m:
            k = int(m.group(1))
            if k == 0:
                idx += 1
            cur = (idx, k)
            res[cur] = []
        elif cur is not None:
            res[cur].append(line)
    if r['trunc'] or r['timeout']:
        if cur is not None:
            res[cur] = res[cur] + ['<<TRUNC>>']
    return res


def canon_num(x):
    x = float(x)
    if x != x:
        return 'nan'
    if x.is_integer() and abs(x) < 1e16:
        return int(x)
    return float('%.12g' % x)


def canon(v):
    if isinstance(v, bool) or v is None or isinstance(v, str):
        return v
    if isinstance(v, (int, float)):
        return canon_num(v)
    if isinstance(v, list):
        return [canon(x) for x in v]
    if isinstance(v, dict):
        return {k: canon(x) for k, x in v.items()}
    return v


def norm(lines):
    out = []
    for l in lines:
        try:
            out.append(json.dumps(canon(json.loads(l)), sort_keys=True, ensure_ascii=False))
        except ValueError:
            out.append('RAW:' + l)
    return out


def main():
    cases_doc = json.load(open(sys.argv[1]))
    cases = {c['id']: c for c in cases_doc['cases']}
    inputs = cases_doc['inputs']
    nums = cases_doc['nums']
    resdir = sys.argv[2]
    det = open(sys.argv[3], 'w')
    impls = ['jq-asan', 'jq-master', 'jq-182', 'jq-171', 'gojq', 'jaq']
    R = {n: load(os.path.join(resdir, n + '.jsonl')) for n in impls}
    R = {n: v for n, v in R.items() if v is not None}
    print('## jq differential run\n')
    print('implementations: ' + ', '.join('%s (%d cases)' % (n, len(v)) for n, v in R.items()) + '\n')

    def inp(c, i):
        if c['inputs'] is None:
            return '(-n)'
        src = nums if c['id'].startswith('num:') else inputs
        return src[i] if i < len(src) else '?'

    # 1. sanitizer
    print('### sanitizer reports (jq-asan)\n')
    groups = collections.defaultdict(list)
    for cid, r in R.get('jq-asan', {}).items():
        if r['san']:
            m = re.search(r'(runtime error: [^\n]*|ERROR: (Address|Leak)Sanitizer: [^\n]*)', r['err'])
            key = m.group(1) if m else 'sanitizer'
            key = re.sub(r'0x[0-9a-f]+', 'X', key)
            groups[key].append(cid)
    if not groups:
        print('none\n')
    for k, ids in sorted(groups.items(), key=lambda x: -len(x[1])):
        print('- `%s`: %d cases, e.g. %s' % (k[:200], len(ids), ', '.join('`%s`' % i for i in ids[:6])))
        det.write('=== SAN %s\n' % k)
        for i in ids:
            det.write('%s :: %s\n%s\n' % (i, cases[i]['exprs'][:3], R['jq-asan'][i]['err'][:6000]))
    print()

    # 2. crashes / timeouts
    print('### crashes, timeouts, truncated output\n')
    any_c = False
    for n in impls:
        if n not in R:
            continue
        for cid, r in R[n].items():
            if (r['rc'] is not None and (r['rc'] < 0 or r['rc'] >= 128) and not r['trunc'] and not r['timeout']) \
                    or r['timeout']:
                any_c = True
                what = 'timeout' if r['timeout'] else 'rc=%s' % r['rc']
                print('- %s `%s` %s: %s' % (n, cid, what, cases[cid]['exprs'][0][:80]))
    if not any_c:
        print('none')
    print()

    # 3. master vs released versions (exact text)
    for old in ('jq-182', 'jq-171'):
        if old not in R or 'jq-master' not in R:
            continue
        print('### jq-master vs %s (exact output)\n' % old)
        cnt = collections.Counter()
        ex = collections.defaultdict(list)
        for cid, c in cases.items():
            a = split_out(R['jq-master'].get(cid))
            b = split_out(R[old].get(cid))
            if a is None or b is None:
                if (a is None) != (b is None):
                    cnt[(cid, 'runs-only-in-one')] += 1
                continue
            for key in set(a) | set(b):
                if a.get(key) != b.get(key):
                    i, k = key
                    e = c['exprs'][k] if k < len(c['exprs']) else '?'
                    cnt[(cid, e)] += 1
                    ex[(cid, e)].append((inp(c, i), b.get(key), a.get(key)))
        for (cid, e), n in sorted(cnt.items(), key=lambda x: -x[1]):
            print('- `%s` `%s`: %d inputs' % (cid, e[:90], n))
            det.write('=== %s DIFF %s %s\n' % (old, cid, e))
            for x in ex[(cid, e)][:12]:
                det.write('  in=%s\n    %s: %s\n    master: %s\n' % (x[0], old, x[1], x[2]))
        if not cnt:
            print('none')
        print()

    # 4. master vs consensus of gojq and jaq
    if all(n in R for n in ('jq-master', 'gojq', 'jaq')):
        print('### jq-master differs while gojq and jaq agree (normalized: sorted keys, 12 digits)\n')
        cnt = collections.Counter()
        ex = collections.defaultdict(list)
        for cid, c in cases.items():
            if c.get('jq_only'):
                continue
            a = split_out(R['jq-master'].get(cid))
            g = split_out(R['gojq'].get(cid))
            j = split_out(R['jaq'].get(cid))
            if a is None or g is None or j is None:
                continue
            for key in a:
                if key not in g or key not in j:
                    continue
                na, ng, nj = norm(a[key]), norm(g[key]), norm(j[key])
                if any('<<TRUNC>>' in x for x in na + ng + nj):
                    continue
                if ng == nj and na != ng:
                    i, k = key
                    e = c['exprs'][k] if k < len(c['exprs']) else '?'
                    cnt[(cid, e)] += 1
                    o171 = split_out(R['jq-171'].get(cid)) if 'jq-171' in R else None
                    ex[(cid, e)].append((inp(c, i), a[key], g[key], j[key], (o171 or {}).get(key)))
        for (cid, e), n in sorted(cnt.items(), key=lambda x: -x[1]):
            print('- `%s` `%s`: %d inputs' % (cid, e[:90], n))
            det.write('=== CONSENSUS %s %s\n' % (cid, e))
            for x in ex[(cid, e)][:12]:
                det.write('  in=%s\n    master: %s\n    gojq: %s\n    jaq: %s\n    1.7.1: %s\n' % x)
        if not cnt:
            print('none')
        print()
    det.close()


if __name__ == '__main__':
    main()
