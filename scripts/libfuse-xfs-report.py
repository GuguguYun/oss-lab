#!/usr/bin/env python3
"""Summaries of libfuse xfstests runs.

  libfuse-xfs-report.py shard <logdir> <xfstests dir> <tests file> <label>
      one daemon/build/shard: writes <logdir>/summary.json, prints markdown
  libfuse-xfs-report.py combine <dir with */summary.json>
      all shards: counts per daemon and build, failures across builds,
      sanitizer reports, daemon exits and hangs
"""
import collections
import difflib
import glob
import json
import os
import re
import sys

SRC = '/opt/lf/src/'


def read(path):
    try:
        with open(path, errors='replace') as f:
            return f.read()
    except OSError:
        return ''


def check_lists(text):
    """Ran / Not run / Failures of the last summary in check's output."""
    res = {}
    for key in ('Ran', 'Not run', 'Failures'):
        found = re.findall(r'^%s:(.*)$' % key, text, re.M)
        res[key] = found[-1].split() if found else []
    return res


def diff_head(xfs, res, test, n=8):
    good = os.path.join(xfs, 'tests', test + '.out')
    bad = os.path.join(res, test + '.out.bad')
    if not os.path.exists(bad):
        return ''
    g = read(good).splitlines()
    b = read(bad).splitlines()
    lines = [l for l in difflib.unified_diff(g, b, lineterm='', n=0)
             if not l.startswith(('---', '+++', '@@'))]
    return '\n'.join(lines[:n])


def frame_of(block):
    """First stack frame in libfuse sources, else the first frame."""
    frames = re.findall(r'#\d+ 0x[0-9a-f]+ in (\S+) (\S+)', block)
    for fn, loc in frames:
        if SRC in loc:
            return '%s %s' % (fn, loc.replace(SRC, ''))
    return '%s %s' % frames[0] if frames else '?'


def sanitizer_reports(logdir, exits):
    out = []
    for path in sorted(glob.glob(os.path.join(logdir, 'asan', '*'))):
        text = read(path)
        pid = path.rsplit('.', 1)[-1]
        test = exits.get(pid, {}).get('test', '?')
        base = os.path.basename(path)
        for m in re.finditer(r'ERROR: AddressSanitizer: (\S+).*?(?=\n\n|\Z)', text, re.S):
            out.append({'file': base, 'kind': 'ASan ' + m.group(1),
                        'frame': frame_of(m.group(0)), 'test': test})
        for m in re.finditer(r'(Direct|Indirect) leak of (\d+) byte.*?(?=\n\n|\Z)', text, re.S):
            out.append({'file': base, 'kind': 'LSan %s leak %s bytes' % (m.group(1).lower(), m.group(2)),
                        'frame': frame_of(m.group(0)), 'test': test})
        for m in re.finditer(r'^(\S+:\d+:\d+): runtime error: (.*)$', text, re.M):
            out.append({'file': base, 'kind': 'UBSan ' + m.group(2)[:120],
                        'frame': m.group(1).replace(SRC, ''), 'test': test})
        if not any(o['file'] == base for o in out) and text.strip():
            out.append({'file': base, 'kind': 'other', 'frame': text.strip().splitlines()[0][:160],
                        'test': test})
    return out


def daemon_events(logdir):
    starts, exits = {}, {}
    for line in read(os.path.join(logdir, 'daemons.log')).splitlines():
        m = re.match(r'(\S+ \S+) (start|exit) pid=(\d+) (?:rc=(\d+) )?test=(\S*) mnt=(\S+)', line)
        if not m:
            continue
        ev = {'time': m.group(1), 'pid': m.group(3), 'test': m.group(5) or '?', 'mnt': m.group(6)}
        if m.group(2) == 'start':
            starts[m.group(3)] = ev
        else:
            ev['rc'] = int(m.group(4))
            exits[m.group(3)] = ev
    return starts, exits


def shard(logdir, xfs, tests_file, label):
    daemon, build, part = label.split('/')
    tests = read(tests_file).split()
    res = os.path.join(logdir, 'results')
    out = read(os.path.join(logdir, 'check.out'))
    lists = check_lists(out) if out else check_lists(read(os.path.join(res, 'check.log')))
    ran, notrun_l, failed = set(lists['Ran']), set(lists['Not run']), set(lists['Failures'])
    notrun = {t: read(os.path.join(res, t + '.notrun')).strip().splitlines()[0:1]
              for t in notrun_l}
    notrun = {t: (r[0] if r else '?') for t, r in notrun.items()}
    fails = {}
    for t in sorted(failed):
        m = re.search(r'^%s\s.*$' % re.escape(t), out, re.M)
        fails[t] = {'line': m.group(0)[:200] if m else '',
                    'diff': diff_head(xfs, res, t),
                    'dmesg': os.path.exists(os.path.join(res, t + '.dmesg'))}
    starts, exits = daemon_events(logdir)
    abnormal = [dict(e, start_test=starts.get(p, {}).get('test', '?'))
                for p, e in exits.items() if e['rc'] != 0]
    alive = [s for p, s in starts.items() if p not in exits]
    hangs = read(os.path.join(logdir, 'hangs.log')).splitlines()
    cores = sorted(os.path.basename(c) for c in glob.glob(os.path.join(logdir, 'cores', 'core*')))
    san = sanitizer_reports(logdir, exits)
    summary = {
        'label': label, 'daemon': daemon, 'build': build, 'shard': part,
        'listed': len(tests), 'ran': len(ran), 'failed': len(failed),
        'notrun': len(notrun_l), 'passed': len(ran - failed - notrun_l),
        'not_reached': sorted(set(tests) - ran - notrun_l),
        'check_exit': read(os.path.join(logdir, 'check-exit')).strip(),
        'fails': fails, 'notrun_reasons': notrun,
        'daemon_starts': len(starts), 'abnormal_exits': abnormal, 'never_exited': alive,
        'hangs': hangs, 'cores': cores, 'sanitizer': san,
    }
    with open(os.path.join(logdir, 'summary.json'), 'w') as f:
        json.dump(summary, f, indent=1)

    p = print
    p('### %s: %d listed, %d passed, %d failed, %d not run, %d not reached (check exit %s)'
      % (label, len(tests), summary['passed'], len(failed), len(notrun_l),
         len(summary['not_reached']), summary['check_exit']))
    p()
    p('daemon starts: %d, abnormal exits: %d, still running at the end: %d, hangs: %d, cores: %d, sanitizer reports: %d'
      % (len(starts), len(abnormal), len(alive), len(hangs), len(cores), len(san)))
    p()
    if abnormal:
        p('| daemon pid | exit status | started in | exited in |')
        p('|---|---|---|---|')
        for e in abnormal:
            p('| %s | %s | %s | %s |' % (e['pid'], e['rc'], e['start_test'], e['test']))
        p()
    for h in hangs:
        p('- hang: ' + h)
    if san:
        p('| kind | where | test | file |')
        p('|---|---|---|---|')
        for s in san:
            p('| %s | `%s` | %s | %s |' % (s['kind'], s['frame'], s['test'], s['file']))
        p()
    if fails:
        p('<details><summary>failures</summary>')
        p()
        p('```')
        for t, f in fails.items():
            p(f['line'] or t)
            if f['diff']:
                p(f['diff'])
            p()
        p('```')
        p('</details>')
        p()
    reasons = collections.Counter(notrun.values())
    if reasons:
        p('<details><summary>not run reasons</summary>')
        p()
        for r, n in reasons.most_common():
            p('- %d: %s' % (n, r))
        p('</details>')
        p()


def combine(top):
    sums = [json.load(open(p)) for p in sorted(glob.glob(os.path.join(top, '*', 'summary.json')))]
    groups = collections.OrderedDict()
    for s in sums:
        groups.setdefault((s['daemon'], s['build']), []).append(s)
    p = print
    p('## xfstests over the libfuse passthrough daemons')
    p()
    p('| daemon | build | shards | listed | passed | failed | not run | not reached | daemon starts | abnormal exits | hangs | sanitizer reports |')
    p('|---|---|---|---|---|---|---|---|---|---|---|---|')
    for (d, b), ss in groups.items():
        tot = lambda k: sum(s[k] if isinstance(s[k], int) else len(s[k]) for s in ss)
        p('| %s | %s | %d | %d | %d | %d | %d | %d | %d | %d | %d | %d |' % (
            d, b, len(ss), tot('listed'), tot('passed'), tot('failed'), tot('notrun'),
            tot('not_reached'), tot('daemon_starts'), tot('abnormal_exits'), tot('hangs'),
            tot('sanitizer')))
    p()
    # which daemon/build each failing test failed on
    fails = collections.defaultdict(dict)
    for s in sums:
        for t, f in s['fails'].items():
            fails[t]['%s/%s' % (s['daemon'], s['build'])] = f
    cols = ['%s/%s' % k for k in groups]
    if fails:
        p('### Failures by daemon and build')
        p()
        p('| test | ' + ' | '.join(c.replace('passthrough', 'pt') for c in cols) + ' |')
        p('|---|' + '---|' * len(cols))
        for t in sorted(fails):
            p('| %s | %s |' % (t, ' | '.join('F' if c in fails[t] else '' for c in cols)))
        p()
    san = [dict(x, where=s['label']) for s in sums for x in s['sanitizer']]
    if san:
        p('### Sanitizer reports')
        p()
        p('| kind | where | test | run |')
        p('|---|---|---|---|')
        seen = collections.Counter((x['kind'], x['frame']) for x in san)
        done = set()
        for x in san:
            k = (x['kind'], x['frame'])
            if k in done:
                continue
            done.add(k)
            p('| %s (x%d) | `%s` | %s | %s |' % (x['kind'], seen[k], x['frame'], x['test'], x['where']))
        p()
    ab = [dict(e, where=s['label']) for s in sums for e in s['abnormal_exits']]
    hangs = [(s['label'], h) for s in sums for h in s['hangs']]
    if ab or hangs:
        p('### Daemon exits with non-zero status, hangs')
        p()
        for e in ab:
            p('- %s: pid %s exit %s, started in %s, exited in %s' % (
                e['where'], e['pid'], e['rc'], e['start_test'], e['test']))
        for l, h in hangs:
            p('- %s: %s' % (l, h))
        p()
    with open(os.path.join(top, 'combined.json'), 'w') as f:
        json.dump({'shards': sums, 'fails': {t: sorted(v) for t, v in fails.items()}}, f, indent=1)


if __name__ == '__main__':
    if sys.argv[1] == 'shard':
        shard(*sys.argv[2:6])
    else:
        combine(sys.argv[2])
