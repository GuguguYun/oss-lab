#!/usr/bin/env python3
"""Command-line scenarios for jq builds: options, files, streams, big inputs.

usage: cli.py <workdir> <details-out> name=binary ... > summary.md

Every scenario is a bash command line using $JQ.  For each build it
records exit code, stdout (sha256 + head), stderr head, wall time and
sanitizer reports, then lists scenarios where the builds differ and
scenarios that are much slower on the first non-asan build than on the
second.
"""
import hashlib
import json
import os
import subprocess
import sys
import time

SETUP = r'''
set -e
cd "$W"
printf '{"a":1,"b":[1,2,{"c":"x"}],"d":{}}\n[1,[2,[3]]]\n"s"\n' > multi.json
printf '{"a":1}' > nonl1.json
printf '{"b":2}' > nonl2.json
printf 'line1\r\nline2\r\n\r\nlast' > crlf.txt
printf 'a\nb' > r1.txt
printf 'c\nd\n' > r2.txt
printf '\xef\xbb\xbf{"bom":true}\n' > bom.json
printf '"\xff\xfe bad \xc3"\n' > badutf8.json
printf 'ok\n\xff\xfe\nend\n' > badutf8.txt
printf 'a\0b\nc\n' > nul.txt
printf '{"a":1,\n "b":[1,2,\n  3,,4]}\n' > err-line3.json
printf '{"a":1}\n{"b":2\n' > trunc.json
printf '\x1e{"a":1}\n\x1e{"b":\n\x1e[3]\n' > seq.json
printf '{"a":1, "a":2}\n' > dupkey.json
printf '[1.000, 1e1000, -0, 100000000000000000000000001, 0.10, 1E2]\n' > nums.json
printf '"\\ud83d\\ude00 \\ud800 \\udc00x \\u00e9"\n' > surr.json
printf 'def f: .a;\ndef g($x): $x + 1;\n' > lib.jq
printf 'import "lib" as lib;\n.[] | lib::f\r\n' > crlf-prog.jq
printf '#!/usr/bin/env jq -f\n# comment \\\n continued comment\n.a\n' > shebang.jq
printf '.a # trailing comment\n| . + 1\n' > comment.jq
printf '{"a": 5}\n' > five.json
mkdir -p mods/sub; printf 'def h: "h";\n' > mods/sub/m.jq; printf '{"k":"meta"}' > mods/sub/m.json
python3 - <<'EOF'
import json, random
random.seed(1)
rows = [{"id": i, "name": "n%d" % i, "tags": ["t%d" % (i % 7), "x"], "v": random.random(),
         "nested": {"a": [i, i + 1], "b": None}} for i in range(100000)]
json.dump(rows, open("big.json", "w"))
with open("big.jsonl", "w") as f:
    for r in rows:
        f.write(json.dumps(r) + "\n")
json.dump({"k%d" % i: i for i in range(300000)}, open("bigobj.json", "w"))
json.dump("x" * 20000000, open("bigstr.json", "w"))
open("deep.json", "w").write("[" * 9000 + "]" * 9000)
open("deeper.json", "w").write("[" * 20000 + "]" * 20000)
open("deepobj.json", "w").write('{"a":' * 9000 + "1" + "}" * 9000)
with open("lines.txt", "w") as f:
    for i in range(500000):
        f.write("line %d with some text, and commas\n" % i)
open("longline.txt", "w").write("y" * 30000000 + "\n")
with open("huge.json", "w") as f:
    f.write("[")
    for i in range(600000):
        f.write(("," if i else "") + json.dumps({"id": i, "s": "v%d" % i, "a": [i, {"b": i % 3}]}))
    f.write("]")
json.dump([str(i) for i in range(100000)], open("strs.json", "w"))
json.dump([[i, i * 2] for i in range(100000)], open("pairs.json", "w"))
EOF
'''

S = r'''
stream_nested|$JQ -c --stream . multi.json
stream_fromstream|$JQ -nc --stream 'fromstream(inputs)' multi.json
stream_truncate|$JQ -c --stream '1|truncate_stream(inputs)' multi.json
stream_trunc_input|$JQ -c --stream . trunc.json
stream_select2|$JQ -c --stream 'select(length==2)' multi.json
stream_errors|$JQ -c --stream-errors . trunc.json
stream_big|$JQ -c --stream 'select(.[0][1]=="name")|.[1]' big.json | tail -1
stream_bigobj_tostream|$JQ -c 'tostream' bigobj.json | tail -1
fromstream_big|$JQ -nc --stream 'fromstream(1|truncate_stream(inputs))' big.json | tail -1
seq_out|$JQ -c --seq '.[]' multi.json | od -c | head -5
seq_in|$JQ -c --seq . seq.json
seq_in_stream|$JQ -c --seq --stream . seq.json
slurp_multi|$JQ -c -s . multi.json nonl1.json nonl2.json
slurp_empty|printf '' | $JQ -c -s .
slurp_ws|printf '  \n ' | $JQ -c -s .
null_inputs|$JQ -nc '[inputs]' multi.json nonl1.json nonl2.json
nonl_concat|$JQ -c . nonl1.json nonl2.json
input_noinput|$JQ -nc 'input, input' nonl1.json
first_inputs|$JQ -nc 'first(inputs)' big.jsonl
limit_inputs|$JQ -nc '[limit(3; inputs)] | length' big.jsonl
input_in_reduce|$JQ -nc 'reduce inputs as $x (0; . + $x.id)' big.jsonl
raw_crlf|$JQ -cR . crlf.txt
raw_slurp_crlf|$JQ -cRs . crlf.txt
raw_files|$JQ -cR . r1.txt r2.txt
raw_slurp_files|$JQ -cRs . r1.txt r2.txt
raw_n_inputs|$JQ -cRn '[inputs]' r1.txt r2.txt
raw_nul|$JQ -cR . nul.txt
raw_badutf8|$JQ -cR . badutf8.txt
raw_lines_count|$JQ -R 'length' lines.txt | tail -1
raw_slurp_split|$JQ -Rs 'split("\n") | length' lines.txt
raw_longline|$JQ -R 'length' longline.txt
bom|$JQ -c . bom.json
badutf8|$JQ -c . badutf8.json
badutf8_ascii|$JQ -a . badutf8.json
surrogates|$JQ -c . surr.json
surrogates_a|$JQ -a . surr.json
surrogates_explode|$JQ -c explode surr.json
dupkey|$JQ -c . dupkey.json
nums_pass|$JQ -c . nums.json
nums_map|$JQ -c 'map(.+0)' nums.json
nums_tostring|$JQ -c 'map(tostring)' nums.json
nums_sort|$JQ -c 'sort, unique' nums.json
argjson_big|$JQ -nc --argjson x 1e1000 '$x, ($x|tostring)'
argjson_int|$JQ -nc --argjson x 100000000000000000001 '[$x, $x+0, ($x|tojson)]'
err_line3|$JQ -c . err-line3.json
err_trunc|$JQ -c . trunc.json
err_missing_file|$JQ -c . nonl1.json missing.json nonl2.json
err_dir|$JQ -c . nonl1.json . nonl2.json
args_pos|$JQ -nc '$ARGS' --args a 'b c' -- -x
jsonargs|$JQ -nc '$ARGS' --jsonargs 1 '{"a":2}' null
jsonargs_bad|$JQ -nc '$ARGS' --jsonargs 1 '{bad'
args_named|$JQ -nc --arg a 1 --argjson b 2 --slurpfile c multi.json --rawfile d r1.txt '[$a,$b,$c,$d,$ARGS.named]'
arg_missing|$JQ -nc --arg a
argjson_badjson|$JQ -nc --argjson a '{'
rawfile_missing|$JQ -nc --rawfile a missing.txt '$a'
indent_0|$JQ --indent 0 . multi.json
indent_7|$JQ --indent 7 . multi.json
indent_8|$JQ --indent 8 . multi.json
tab|$JQ --tab . multi.json
sortkeys|$JQ -S -c . bigobj.json | head -c 60
color|$JQ -C . multi.json | od -c | head -8
color_env|JQ_COLORS='0;31:0;32:0;33:0;34:0;35:0;36:0;37:1;31' $JQ -C -c . multi.json | od -c | head -6
color_env_bad|JQ_COLORS='garbage' $JQ -C -c . nonl1.json | od -c | head -3
ascii_out|$JQ -a -c . surr.json
join_out|$JQ -j '.[]?' multi.json
raw_out|$JQ -r '.b[]?' multi.json
raw0|$JQ --raw-output0 '.b[]?|tostring' multi.json | od -c | head -3
raw0_nul|$JQ -n --raw-output0 '"a\u0000b"' | od -c | head -3
exit_false|$JQ -e '.x' nonl1.json
exit_null_last|$JQ -e '.a, null' nonl1.json
exit_empty|$JQ -e 'empty' nonl1.json
exit_err|$JQ -e 'error("x")' nonl1.json
halt_err_str|$JQ -n '"bye" | halt_error'
halt_err_obj|$JQ -n '{"a":1} | halt_error(1)'
halt|$JQ -n '1, halt, 2'
filename|$JQ -c 'input_filename' multi.json nonl1.json
lineno|$JQ -c 'input_line_number' multi.json
loc|$JQ -nc '$__loc__'
module_import|$JQ -L . -c 'import "lib" as lib; [lib::f]' multi.json
module_include|$JQ -L . -nc 'include "lib"; g(1)'
module_sub|$JQ -L mods -nc 'import "sub/m" as m; import "sub/m" as $d; [m::h, $d]'
module_meta|$JQ -L mods -nc '"sub/m" | modulemeta | .deps'
module_missing|$JQ -L . -nc 'import "nope" as n; 1'
crlf_prog|$JQ -L . -c -f crlf-prog.jq multi.json
shebang|$JQ -f shebang.jq five.json
comment_prog|$JQ -f comment.jq five.json
from_file_args|$JQ -n -f comment.jq --args a b
deep_ok|$JQ -c 'length' deep.json
deep_too|$JQ -c 'length' deeper.json
deep_obj|$JQ -c '[paths]|length' deepobj.json
deep_print|$JQ -c . deep.json | wc -c
deep_tostream|$JQ -c '[tostream]|length' deep.json
big_identity|$JQ -c . big.json | wc -c
big_pretty|$JQ . big.json | wc -c
big_select|$JQ -c '.[] | select(.id % 50000 == 0) | .name' big.json
big_group|$JQ -c 'group_by(.tags[0]) | map(length)' big.json
big_sort|$JQ -c 'sort_by(.v) | .[0].id' big.json
big_unique|$JQ -c 'map(.tags[0]) | unique' big.json
big_paths|$JQ -c '[paths] | length' big.json
big_walk|$JQ -c 'walk(if type=="number" then .+1 else . end) | length' big.json
big_tostream|$JQ -c '[tostream] | length' big.json
big_del|$JQ -c 'del(.[] | select(.id % 2 == 0)) | length' big.json
big_delpaths|$JQ -c '[paths(type=="null")] as $p | delpaths($p) | length' big.json
big_to_entries|$JQ -c 'to_entries | length' bigobj.json
big_with_entries|$JQ -c 'with_entries(.value += 1) | length' bigobj.json
big_keys|$JQ -c 'keys | length' bigobj.json
big_has|$JQ -c '[range(0;300000;7) as $i | has("k\($i)")] | all' bigobj.json
big_add_str|$JQ -c 'add | length' strs.json
big_join|$JQ -c 'join(",") | length' strs.json
big_tsv|$JQ -r '.[] | @tsv' pairs.json | tail -1
big_csv|$JQ -r '.[] | @csv' pairs.json | wc -l
big_test|$JQ -c '[.[] | select(test("^1[0-9]*9$"))] | length' strs.json
big_gsub_long|$JQ -c 'gsub("x"; "y") | length' bigstr.json
big_split_long|$JQ -c 'split("") | length' bigstr.json
big_explode|$JQ -c 'explode | length' bigstr.json
big_ltrimstr|$JQ -c 'ltrimstr("xxx") | length' bigstr.json
big_index|$JQ -c 'index("y")' bigstr.json
big_tojson|$JQ -c 'tojson | length' big.json
big_fromjson|$JQ -c 'tojson | fromjson | length' big.json
big_reduce|$JQ -c 'reduce .[] as $x ({}; .[$x.tags[0]] += 1)' big.json
big_limit|$JQ -c '[limit(5; .[])] | length' big.json
big_slurp_jsonl|$JQ -cs 'length' big.jsonl
big_lines_inputs|$JQ -nR '[inputs] | length' lines.txt
big_input_reduce|$JQ -n 'reduce inputs as $l (0; . + ($l.v > 0.5 | if . then 1 else 0 end))' big.jsonl
big_array_build|$JQ -nc '[range(1000000)] | length'
big_obj_build|$JQ -nc 'reduce range(200000) as $i ({}; .["k\($i)"] = $i) | length'
big_str_concat|$JQ -nc 'reduce range(200000) as $i (""; . + "ab") | length'
big_array_append|$JQ -nc 'reduce range(200000) as $i ([]; . + [$i]) | length'
big_setpath|$JQ -nc 'reduce range(100000) as $i (null; .[$i] = $i) | length'
big_indices|$JQ -c '[.[] | .id] | indices(199999)' big.json
big_contains|$JQ -c 'map(.name) | contains(["n199999"])' big.json
big_inside|$JQ -c 'map(.id) | inside([range(300000)])' big.json
big_sub_many|$JQ -Rs '[match("line"; "g")] | length' lines.txt
big_scan|$JQ -Rs '[scan("[0-9]+")] | length' lines.txt
big_splits|$JQ -Rs '[splits("\n")] | length' lines.txt
big_ascii_down|$JQ -Rs 'ascii_downcase | length' lines.txt
big_tostring_nums|$JQ -nc '[range(500000) | tostring] | length'
big_tonumber|$JQ -c 'map(tonumber) | add' strs.json
big_flatten|$JQ -c '[.[] | .tags] | flatten | length' big.json
big_min_by|$JQ -c 'min_by(.v) | .id' big.json
big_any|$JQ -c 'any(.[]; .id == 199999)' big.json
big_getpath|$JQ -c '[paths] as $ps | [$ps[:10000][] as $p | getpath($p)] | length' big.json
big_env|$JQ -nc '[range(100000) | $ENV.HOME] | length'
big_format_sh|$JQ -r '[.[] | .name] | @sh' big.json | wc -c
pipe_head|$JQ -c '.[]' big.json | head -1
huge_stream|$JQ -cn --stream 'fromstream(1|truncate_stream(inputs))' huge.json | wc -l
huge_stream_select|$JQ -c --stream 'select(length==2 and .[0][1]=="s") | .[1]' huge.json | wc -l
huge_iter|$JQ -c '.[]' huge.json | wc -l
huge_inputs_reduce|$JQ -c '.[]' huge.json | $JQ -n 'reduce inputs as $x (0; . + 1)'
huge_slurp|$JQ -c '.[]' huge.json | $JQ -s 'length'
huge_tostream|$JQ -c 'tostream' huge.json | wc -l
pipe_head_nl|$JQ -cn 'range(100000000)' | head -2
'''


def run(binary, cmd, w, timeout=300, limit=True):
    env = dict(os.environ, JQ=binary, W=w, TZ='UTC', LC_ALL='C.UTF-8')
    t0 = time.time()
    tf = os.path.join(w, '.time')
    try:
        os.unlink(tf)
    except OSError:
        pass
    try:
        p = subprocess.run(['/usr/bin/time', '-f', '%M', '-o', tf, 'bash', '-c', ('ulimit -v 6000000; ' if limit else '') + 'set -o pipefail; ' + cmd], cwd=w,
                           env=env, capture_output=True, timeout=timeout)
        rc, out, err = p.returncode, p.stdout, p.stderr
    except subprocess.TimeoutExpired as e:
        rc, out, err = 'timeout', e.stdout or b'', e.stderr or b''
    dt = time.time() - t0
    try:
        rss = int(open(tf).read().strip().split()[-1]) // 1024
    except (OSError, ValueError, IndexError):
        rss = -1
    errs = err.decode('utf-8', 'replace')
    san = any(k in errs for k in ('runtime error:', 'AddressSanitizer', 'LeakSanitizer'))
    return {'rc': rc, 'sha': hashlib.sha256(out).hexdigest()[:12], 'out': out[:600].decode('utf-8', 'replace'),
            'err': errs[:600] if not san else errs[:8000], 'time': round(dt, 3), 'rss': rss, 'san': san}


def main():
    w, det_path = sys.argv[1], sys.argv[2]
    impls = [a.split('=', 1) for a in sys.argv[3:]]
    os.makedirs(w, exist_ok=True)
    subprocess.run(['bash', '-c', SETUP], env=dict(os.environ, W=w), check=True)
    scen = [l.split('|', 1) for l in S.strip().split('\n') if l.strip()]
    res = {}
    for name, b in impls:
        res[name] = {}
        for sid, cmd in scen:
            if 'asan' in name and sid.startswith(('big_', 'huge_', 'stream_big', 'fromstream_big', 'raw_lines', 'raw_slurp_split', 'raw_longline', 'pipe_')):
                res[name][sid] = {'rc': 'skip', 'sha': '', 'out': '', 'err': '', 'time': 0, 'rss': 0, 'san': False}
                continue
            print('%s %s ...' % (name, sid), file=sys.stderr, flush=True)
            res[name][sid] = run(b, cmd, w, limit='asan' not in name)
            print('  rc=%s t=%s rss=%s' % (res[name][sid]['rc'], res[name][sid]['time'], res[name][sid]['rss']),
                  file=sys.stderr, flush=True)
        print('%s done' % name, file=sys.stderr)
    json.dump(res, open(det_path + '.json', 'w'), indent=1)
    det = open(det_path, 'w')
    names = [n for n, _ in impls]
    print('## jq command-line scenarios (%d)\n' % len(scen))
    print('### sanitizer reports\n')
    found = False
    for n in names:
        for sid, _ in scen:
            r = res[n][sid]
            if r['san']:
                found = True
                first = [l for l in r['err'].split('\n') if 'runtime error' in l or 'Sanitizer' in l][:1]
                print('- %s `%s`: %s' % (n, sid, first[0][:200] if first else ''))
                det.write('=== SAN %s %s\n%s\n' % (n, sid, r['err']))
    if not found:
        print('none')
    print('\n### differences between builds (rc / stdout / stderr)\n')
    plain = [n for n in names if 'asan' not in n]
    for sid, cmd in scen:
        rs = [res[n][sid] for n in plain]
        keyset = set((r['rc'], r['sha'], r['err'][:200]) for r in rs)
        if len(keyset) > 1:
            print('- `%s`: ' % sid + '; '.join('%s rc=%s out=%s' % (n, res[n][sid]['rc'], res[n][sid]['sha'])
                                               for n in plain))
            det.write('=== DIFF %s :: %s\n' % (sid, cmd))
            for n in names:
                r = res[n][sid]
                det.write('--- %s rc=%s t=%s\nOUT: %s\nERR: %s\n' % (n, r['rc'], r['time'], r['out'][:400],
                                                                     r['err'][:400]))
    print('\n### time (s) / max RSS (MB), scenarios over 0.5 s or 100 MB\n')
    print('| scenario | ' + ' | '.join(names) + ' |')
    print('|---|' + '---|' * len(names))
    for sid, _ in scen:
        ts = [res[n][sid]['time'] for n in names]
        ms = [res[n][sid]['rss'] for n in names]
        if max(ts) > 0.5 or max(ms) > 100:
            print('| %s | ' % sid + ' | '.join('%s / %s' % (t, m) for t, m in zip(ts, ms)) + ' |')
    det.close()


if __name__ == '__main__':
    main()
