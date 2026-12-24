#!/usr/bin/env python3
"""usage: compare.py <resdir> label... > summary.md  (reads <resdir>/<label>/results.json)"""
import json
import os
import sys

KEYS = ('rc', 'after_rc', 'json', 'error', 'client_san', 'server_san', 'recv_gt_sent', 'bad_intervals', 'udp_bad',
        'client_hang', 'server_no_exit_on_sigint', 'stream_bad_lines', 'second_rc', 'server_exit', 'server_start')


def flag(r):
    if r is None:
        return None
    bad = []
    if r.get('rc') not in (0,) and r.get('mode') not in ('killclient', 'killserver'):
        bad.append('rc=%s' % r.get('rc'))
    for k in ('after_rc',):
        if k in r and r[k] != 0:
            bad.append('%s=%s' % (k, r[k]))
    if r.get('json') is False and r.get('mode') not in ('text', 'stream', 'killclient'):
        bad.append('json-invalid')
    for k in ('error',):
        if r.get(k) and r.get('mode') not in ('killserver', 'busy'):
            bad.append('error=%s' % str(r[k])[:80])
    for k in ('client_san', 'server_san', 'recv_gt_sent', 'udp_bad', 'client_hang', 'server_no_exit_on_sigint'):
        if r.get(k):
            bad.append(k)
    if r.get('bad_intervals'):
        bad.append('bad_intervals=%s' % r['bad_intervals'])
    if r.get('stream_bad_lines'):
        bad.append('stream_bad_lines=%s' % r['stream_bad_lines'])
    if r.get('mode') == 'oneoff' and r.get('server_exit') != 0:
        bad.append('server_exit=%s' % r.get('server_exit'))
    if r.get('server_start') is False:
        bad.append('server_start_failed')
    return bad


def main():
    d = sys.argv[1]
    labels = sys.argv[2:]
    R = {}
    for l in labels:
        p = os.path.join(d, l, 'results.json')
        R[l] = json.load(open(p)) if os.path.exists(p) else {}
    names = []
    for l in labels:
        for n in R[l]:
            if n not in names:
                names.append(n)
    print('## iperf3 scenarios\n')
    print('| scenario | ' + ' | '.join(labels) + ' |')
    print('|---|' + '---|' * len(labels))
    for n in names:
        fl = [flag(R[l].get(n)) for l in labels]
        if any(f for f in fl):
            print('| %s | ' % n + ' | '.join(('ok' if f == [] else '-' if f is None else '<br>'.join(f)) for f in fl) + ' |')
    print('\n### TCP sent/received bytes, UDP counters (first label)\n')
    for n in names:
        r = R[labels[0]].get(n) or {}
        if 'tcp' in r or 'udp' in r:
            print('- %s: tcp=%s rev=%s udp=%s %s secs=%s' % (n, r.get('tcp'), r.get('tcp_rev'), r.get('udp'),
                                                          r.get('udp_sent_recv', ''), r.get('secs')))


if __name__ == '__main__':
    main()
