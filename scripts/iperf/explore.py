#!/usr/bin/env python3
"""iperf3 scenarios on loopback with one build.

usage: explore.py <label> <iperf3-binary> <outdir> [scenario-substring...]

For each scenario: start a server on its own port, run the client with -J,
then check exit codes, that the JSON parses, the end summary (sent vs
received bytes, UDP loss counters, interval times), that the server
still answers a plain 1-second test afterwards, and sanitizer reports in
the client and server stderr.  Writes <outdir>/results.json.
"""
import json
import os
import signal
import socket
import subprocess
import sys
import time

# name | server args | client args | mode
SCEN = r'''
tcp|| -t 2|normal
tcp_R|| -t 2 -R|normal
tcp_bidir|| -t 2 --bidir|normal
tcp_P4|| -t 2 -P 4|normal
tcp_P64_R|| -t 2 -P 64 -R|normal
tcp_P128_bidir|| -t 2 -P 128 --bidir|normal
tcp_n|| -n 200M|normal
tcp_n_R|| -n 200M -R|normal
tcp_n_bidir|| -n 200M --bidir|normal
tcp_k|| -k 2000|normal
tcp_k_R|| -k 2000 -R|normal
tcp_n_small|| -n 1K|normal
tcp_n_small_R|| -n 1K -R|normal
tcp_l1|| -t 1 -l 1|normal
tcp_l1M|| -t 2 -l 1M|normal
tcp_l_odd|| -t 1 -l 1001 -R|normal
tcp_w|| -t 2 -w 64K|normal
tcp_M|| -t 2 -M 1000|normal
tcp_N|| -t 2 -N|normal
tcp_Z|| -t 2 -Z|normal
tcp_Z_R|| -t 2 -Z -R|normal
tcp_F|| -t 2 -F /tmp/iperf-src.bin|normal
tcp_F_n|| -F /tmp/iperf-src.bin|normal
tcp_F_R|| -t 2 -R -F /tmp/iperf-dst.bin|normal
tcp_O|| -t 3 -O 1|normal
tcp_O_R|| -t 3 -O 1 -R|normal
tcp_O_bidir|| -t 3 -O 1 --bidir|normal
tcp_i0|| -t 2 -i 0|normal
tcp_i01|| -t 1 -i 0.1|normal
tcp_i_long|| -t 2 -i 5|normal
tcp_jsonstream|| -t 2 --json-stream|stream
tcp_jsonstream_R|| -t 2 --json-stream -R|stream
tcp_gso|| -t 2 --get-server-output|normal
tcp_gso_R|| -t 2 --get-server-output -R|normal
tcp_gso_bidir|| -t 2 --get-server-output --bidir|normal
tcp_forceflush|| -t 2 --forceflush|normal
tcp_timestamps|| -t 2 --timestamps|text
tcp_title|| -t 1 -T title|text
tcp_extra|| -t 1 --extra-data x|normal
tcp_C|| -t 2 -C reno|normal
tcp_cport|| -t 2 -P 4 --cport 40100|normal
tcp_cport_R|| -t 2 -P 4 --cport 40200 -R|normal
tcp_6|-6| -t 2 -6 -c ::1|normal6
tcp_B|| -t 2 -B 127.0.0.1|normal
tcp_bind_dev|| -t 2 --bind-dev lo|normal
tcp_ct|| -t 2 --connect-timeout 500|normal
tcp_rcvto|| -t 2 --rcv-timeout 1000|normal
tcp_sndto|| -t 2 --snd-timeout 1000|normal
tcp_cntlka|| -t 2 --cntl-ka|normal
tcp_fq|| -t 2 --fq-rate 50M|normal
tcp_b|| -t 2 -b 100M|normal
tcp_b_R|| -t 2 -b 100M -R|normal
tcp_b_pacing|| -t 2 -b 100M --pacing-timer 1000|normal
tcp_repeating|| -t 1 --repeating-payload|normal
tcp_skiprx|| -t 2 --skip-rx-copy|normal
tcp_skiprx_R|| -t 2 --skip-rx-copy -R|normal
tcp_mptcp|| -t 2 -m|normal
tcp_A|| -t 2 -A 0,1|normal
tcp_S|| -t 1 -S 16|normal
tcp_dscp|| -t 1 --dscp af11|normal
tcp_srvlimit|--server-bitrate-limit 50M| -t 3|normal
tcp_srvmax|--server-max-duration 2| -t 5|normal
udp|| -u -t 2|normal
udp_b0|| -u -b 0 -t 2|normal
udp_b2G|| -u -b 2G -t 2|normal
udp_R|| -u -R -t 2 -b 100M|normal
udp_bidir|| -u --bidir -t 2 -b 100M|normal
udp_P4|| -u -P 4 -t 2 -b 50M|normal
udp_P4_R|| -u -P 4 -t 2 -b 50M -R|normal
udp_l16|| -u -l 16 -t 1|normal
udp_l9000|| -u -l 9000 -t 2 -b 500M|normal
udp_l65507|| -u -l 65507 -t 2 -b 500M|normal
udp_64bit|| -u --udp-counters-64bit -t 2 -b 100M|normal
udp_n|| -u -n 20M -b 200M|normal
udp_n_R|| -u -n 20M -b 200M -R|normal
udp_k|| -u -k 2000 -b 200M|normal
udp_O|| -u -O 1 -t 3 -b 100M|normal
udp_O_R|| -u -O 1 -t 3 -b 100M -R|normal
udp_gsro|| -u --gsro -t 2 -b 1G|normal
udp_gsro_R|| -u --gsro -t 2 -b 1G -R|normal
udp_df|| -u --dont-fragment -t 1|normal
udp_skiprx|| -u --skip-rx-copy -t 2 -b 200M|normal
udp_jsonstream|| -u -t 2 --json-stream|stream
udp_gso|| -u -t 2 --get-server-output|normal
udp_srvlimit|--server-bitrate-limit 50M| -u -t 3 -b 200M|normal
sctp|| --sctp -t 2|normal
sctp_R|| --sctp -t 2 -R|normal
srv_J|-J| -t 2|normal
srv_1|-1| -t 1|oneoff
srv_idle|--idle-timeout 2| -t 1|normal
srv_jsonstream|--json-stream| -t 2|normal
kill_client|| -t 20|killclient
kill_client_R|| -t 20 -R|killclient
kill_client_bidir|| -t 20 --bidir|killclient
kill_client_udp|| -u -t 20 -b 100M|killclient
kill_client_udp_R|| -u -t 20 -b 100M -R|killclient
kill_client_P8_R|| -t 20 -P 8 -R|killclient
stop_client|| -t 4|stopclient
stop_client_R|| -t 4 -R|stopclient
garbage_ctrl|| -t 1|garbage
half_open|| -t 1|halfopen
busy|| -t 4|busy
srv_kill|| -t 20|killserver
srv_kill_R|| -t 20 -R|killserver
netem_loss|| -t 3|netem_loss
netem_loss_udp|| -u -t 3 -b 50M|netem_loss
netem_delay|| -t 3 -R|netem_delay
'''


def listen_wait(port, v6=False, t=5):
    end = time.time() + t
    while time.time() < end:
        o = subprocess.run(['ss', '-Hltn', 'sport = :%d' % port], capture_output=True, text=True).stdout
        if o.strip():
            return True
        time.sleep(0.05)
    return False


def san(text):
    return any(k in text for k in ('runtime error:', 'AddressSanitizer', 'LeakSanitizer'))


def check_json(out, cargs):
    res = {'json': False}
    try:
        j = json.loads(out)
    except ValueError as e:
        res['json_err'] = str(e)[:100]
        return res
    res['json'] = True
    if 'error' in j:
        res['error'] = j['error']
    end = j.get('end', {})
    udp = ' -u' in cargs
    res['intervals'] = len(j.get('intervals', []))
    bad_iv = []
    for k, iv in enumerate(j.get('intervals', [])):
        s = iv.get('sum', {})
        if s.get('seconds', 1) <= 0 or s.get('bytes', 0) < 0 or s.get('end', 0) < s.get('start', 0):
            bad_iv.append(k)
    if bad_iv:
        res['bad_intervals'] = bad_iv[:5]
    if udp:
        s = end.get('sum', {})
        res['udp'] = {k: s.get(k) for k in ('bytes', 'packets', 'lost_packets', 'lost_percent', 'jitter_ms')}
        if s.get('lost_packets', 0) < 0 or not (0 <= s.get('lost_percent', 0) <= 100):
            res['udp_bad'] = True
        rs = end.get('sum_received', {})
        ss = end.get('sum_sent', {})
        if rs and ss:
            res['udp_sent_recv'] = [ss.get('bytes'), rs.get('bytes'), ss.get('packets'), rs.get('packets'), rs.get('lost_packets')]
    else:
        ss, rs = end.get('sum_sent', {}), end.get('sum_received', {})
        res['tcp'] = [ss.get('bytes'), rs.get('bytes'), ss.get('seconds'), rs.get('seconds')]
        if ss and rs and ss.get('bytes') is not None and rs.get('bytes') is not None:
            if rs['bytes'] > ss['bytes']:
                res['recv_gt_sent'] = True
        rb = end.get('sum_sent_bidir_reverse', {}), end.get('sum_received_bidir_reverse', {})
        if rb[0] or rb[1]:
            res['tcp_rev'] = [rb[0].get('bytes'), rb[1].get('bytes')]
    if 'server_output_json' in j or 'server_output_text' in j:
        res['server_output'] = True
    return res


def main():
    label, binary, outdir = sys.argv[1:4]
    only = sys.argv[4:]
    os.makedirs(outdir, exist_ok=True)
    if not os.path.exists('/tmp/iperf-src.bin'):
        with open('/tmp/iperf-src.bin', 'wb') as f:
            f.write(os.urandom(50 * 1024 * 1024))
    results = {}
    rows = [l.split('|') for l in SCEN.strip().split('\n')]
    for idx, (name, sargs, cargs, mode) in enumerate(rows):
        if only and not any(o in name for o in only):
            continue
        port = 5300 + idx
        v6 = mode == 'normal6'
        r = {'mode': mode}
        sl = open(os.path.join(outdir, name + '.server.log'), 'w')
        srv = subprocess.Popen([binary, '-s', '-p', str(port)] + sargs.split(), stdout=sl, stderr=subprocess.STDOUT)
        if not listen_wait(port, v6):
            r['server_start'] = False
        host = [] if '-c' in cargs.split() else ['-c', '127.0.0.1']
        json_flag = [] if mode in ('text', 'stream') else ['-J']
        cmd = [binary] + host + ['-p', str(port)] + json_flag + cargs.split()
        t0 = time.time()
        tc = None
        try:
            if mode.startswith('netem'):
                q = 'loss 20%' if mode == 'netem_loss' else 'delay 100ms'
                subprocess.run('sudo tc qdisc add dev lo root netem ' + q, shell=True)
            if mode in ('normal', 'normal6', 'text', 'stream', 'oneoff') or mode.startswith('netem'):
                c = subprocess.run(cmd, capture_output=True, timeout=90)
                r['rc'], out, err = c.returncode, c.stdout.decode('utf-8', 'replace'), c.stderr.decode('utf-8', 'replace')
            elif mode in ('killclient', 'stopclient', 'killserver'):
                c = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                time.sleep(2)
                if mode == 'killclient':
                    c.kill()
                elif mode == 'stopclient':
                    c.send_signal(signal.SIGSTOP)
                    time.sleep(3)
                    c.send_signal(signal.SIGCONT)
                else:
                    srv.kill()
                try:
                    o, e = c.communicate(timeout=90)
                except subprocess.TimeoutExpired:
                    c.kill()
                    o, e = c.communicate()
                    r['client_hang'] = True
                r['rc'], out, err = c.returncode, o.decode('utf-8', 'replace'), e.decode('utf-8', 'replace')
            elif mode == 'garbage':
                s = socket.create_connection(('127.0.0.1', port))
                s.sendall(b'GET / HTTP/1.0\r\n\r\n' + os.urandom(200))
                time.sleep(1)
                s.close()
                c = subprocess.run(cmd, capture_output=True, timeout=90)
                r['rc'], out, err = c.returncode, c.stdout.decode('utf-8', 'replace'), c.stderr.decode('utf-8', 'replace')
            elif mode == 'halfopen':
                s = socket.create_connection(('127.0.0.1', port))
                s.sendall(b'x' * 10)
                time.sleep(1)
                c = subprocess.run(cmd, capture_output=True, timeout=90)
                r['rc'], out, err = c.returncode, c.stdout.decode('utf-8', 'replace'), c.stderr.decode('utf-8', 'replace')
                r['first_rc_while_halfopen'] = r['rc']
                s.close()
            elif mode == 'busy':
                c1 = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                time.sleep(1)
                c2 = subprocess.run(cmd, capture_output=True, timeout=90)
                r['second_rc'] = c2.returncode
                r['second_out'] = c2.stdout.decode('utf-8', 'replace')[-300:]
                o, e = c1.communicate(timeout=90)
                r['rc'], out, err = c1.returncode, o.decode('utf-8', 'replace'), e.decode('utf-8', 'replace')
        except subprocess.TimeoutExpired as ex:
            r['rc'], out, err = 'timeout', (ex.stdout or b'').decode('utf-8', 'replace'), (ex.stderr or b'').decode('utf-8', 'replace')
        finally:
            if mode.startswith('netem'):
                subprocess.run('sudo tc qdisc del dev lo root', shell=True)
        r['secs'] = round(time.time() - t0, 2)
        r['client_san'] = san(err)
        r['client_err'] = err[-1500:] if r['client_san'] else err[-300:]
        if mode in ('normal', 'normal6', 'oneoff', 'killclient', 'stopclient', 'garbage', 'halfopen', 'busy',
                    'killserver') or mode.startswith('netem'):
            r.update(check_json(out, ' ' + cargs))
        else:
            r['out_tail'] = out[-400:]
            if mode == 'stream':
                bad = 0
                for line in out.splitlines():
                    try:
                        json.loads(line)
                    except ValueError:
                        bad += 1
                r['stream_bad_lines'] = bad
        # server still serving?
        if mode not in ('oneoff', 'killserver') and srv.poll() is None:
            t1 = time.time()
            try:
                p2 = subprocess.run([binary, '-c', '::1' if v6 else '127.0.0.1', '-p', str(port), '-t', '1', '-J',
                                     '--connect-timeout', '3000'], capture_output=True, timeout=40)
                r['after_rc'] = p2.returncode
                if p2.returncode != 0:
                    r['after_out'] = p2.stdout.decode('utf-8', 'replace')[-300:]
            except subprocess.TimeoutExpired:
                r['after_rc'] = 'timeout'
            r['after_secs'] = round(time.time() - t1, 2)
        elif mode == 'oneoff':
            try:
                srv.wait(timeout=10)
                r['server_exit'] = srv.returncode
            except subprocess.TimeoutExpired:
                r['server_exit'] = 'still running'
        if srv.poll() is None:
            srv.send_signal(signal.SIGINT)
            try:
                srv.wait(timeout=10)
            except subprocess.TimeoutExpired:
                srv.kill()
                srv.wait()
                r['server_no_exit_on_sigint'] = True
        r['server_rc'] = srv.returncode
        sl.close()
        slog = open(os.path.join(outdir, name + '.server.log'), errors='replace').read()
        r['server_san'] = san(slog)
        if r['server_san']:
            r['server_log'] = slog[-3000:]
        results[name] = r
        print('%s %s: %s' % (label, name, json.dumps({k: r.get(k) for k in ('rc', 'secs', 'after_rc', 'error', 'client_san',
                                                                           'server_san')})), flush=True)
    json.dump(results, open(os.path.join(outdir, 'results.json'), 'w'), indent=1)


if __name__ == '__main__':
    main()
