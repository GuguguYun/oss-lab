#!/usr/bin/env python3
"""Run the cases of gen.py with one implementation.

usage: run.py <name> <binary> <cases.json> <out.jsonl> [jobs] [timeout]

Writes one JSON line per case: id, rc, out (stdout text, capped), trunc,
timeout, err (stderr, capped), san (sanitizer report seen).
"""
import json
import os
import subprocess
import sys
import threading
from concurrent.futures import ThreadPoolExecutor

CAP = 1 << 20


def run_one(binary, case, timeout):
    args = [binary, '-c']
    if case['inputs'] is None:
        args.append('-n')
    args.append(case['prog'])
    env = dict(os.environ, TZ='UTC', LC_ALL='C.UTF-8')
    p = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
    res = {'out': b'', 'err': b'', 'trunc': False}

    def feed():
        try:
            if case['inputs'] is not None:
                p.stdin.write(case['inputs'].encode())
            p.stdin.close()
        except (BrokenPipeError, OSError):
            pass

    def rd_out():
        buf = bytearray()
        while True:
            chunk = p.stdout.read(65536)
            if not chunk:
                break
            buf += chunk
            if len(buf) > CAP:
                res['trunc'] = True
                p.kill()
                break
        res['out'] = bytes(buf[:CAP])

    def rd_err():
        res['err'] = p.stderr.read()

    ts = [threading.Thread(target=f) for f in (feed, rd_out, rd_err)]
    for t in ts:
        t.start()
    timed_out = False
    try:
        p.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        timed_out = True
        p.kill()
        p.wait()
    for t in ts:
        t.join()
    err = res['err'].decode('utf-8', 'replace')
    san = ('runtime error:' in err or 'AddressSanitizer' in err or 'LeakSanitizer' in err
           or 'UndefinedBehaviorSanitizer' in err)
    return {'id': case['id'], 'rc': p.returncode, 'out': res['out'].decode('utf-8', 'replace'),
            'trunc': res['trunc'], 'timeout': timed_out, 'err': err[:20000] if san else err[:2000], 'san': san}


def main():
    name, binary, cases_path, out_path = sys.argv[1:5]
    jobs = int(sys.argv[5]) if len(sys.argv) > 5 else os.cpu_count()
    timeout = float(sys.argv[6]) if len(sys.argv) > 6 else 20
    cases = json.load(open(cases_path))['cases']
    if not name.startswith('jq'):
        cases = [c for c in cases if not c.get('jq_only')]
    with ThreadPoolExecutor(jobs) as ex, open(out_path, 'w') as f:
        for r in ex.map(lambda c: run_one(binary, c, timeout), cases):
            f.write(json.dumps(r) + '\n')
    print('%s: %d cases' % (name, len(cases)), file=sys.stderr)


if __name__ == '__main__':
    main()
