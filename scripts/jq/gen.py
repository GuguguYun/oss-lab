#!/usr/bin/env python3
"""Generate differential test cases for jq-like programs.

usage: gen.py <jq-binary-for-builtins-list> > cases.json

Each case is {"id", "prog", "inputs" (JSON text, one value per line) or
null for -n, "split": bool}.  A program is a comma-separated list of
sub-cases, each `"<<C:k>>", (try (EXPR) catch "<<E>>")`, so one process
covers many expressions and one error does not hide the others.  run.py
splits the output back on the markers.
"""
import itertools
import json
import os
import random
import subprocess
import sys

random.seed(20261225)

INPUTS = [
    'null', 'true', 'false', '0', '-0', '1', '-1', '2', '1.5', '-2.5', '1e17', '1e300', '0.1',
    '""', '"a"', '"abc"', '"aBc ü 日本"', '"1"', '" 2 "', '"1e3"', '"a,b, c"',
    '"2015-03-05T23:51:47Z"', '"a\\u0000b"',
    '[]', '[1,2,3]', '[3,1,2,1]', '["a","b"]', '[[1,2],[3]]', '[{"a":1},{"a":2,"b":3}]',
    '[null,true,false,0,"",[],{}]',
    '{}', '{"a":1,"b":[1,2]}', '{"b":2,"a":{"c":null}}',
]

ARGS1 = ['.', '0', '1', '-1', '2', '1.5', '"a"', '""', '"b"', 'null', '[]', '[1]', '[1,2]',
         '{"a":1}', 'true', 'false', '.[]?', '.a?', '.[0]?', 'empty', '(1,2)', '"[a-c]"',
         '"(?<x>a)"', '"x"', '"g"', 'length', 'type', '.[1:]?', 'keys?', 'tostring',
         '["a"]', '[0,"a"]']
ARGS2 = ['.', '0', '1', '-1', '"a"', '""', 'null', '[1]', '"g"', '"x"', 'empty', '(1,2)']
ARGS3 = ['.', '0', '1', '"a"', 'null', '"g"']

SKIP = {
    'now/0', 'input/0', 'inputs/0', 'debug/0', 'debug/1', 'stderr/0', 'input_filename/0',
    'input_line_number/0', 'halt/0', 'halt_error/0', 'halt_error/1', 'env/0',
    'get_search_list/0', 'get_prog_origin/0', 'get_jq_origin/0', 'modulemeta/0',
    'builtins/0', 'have_decnum/0', 'have_literal_numbers/0', '$__loc__/0',
    'input_line_number/0', 'splits/0', 'getpath/0',
}
# builtins whose sub-cases may not terminate: one process per sub-case
SPLIT = {'recurse', 'repeat', 'while', 'until', 'range', 'limit', 'skip', 'nth', 'first',
         'combinations', 'walk', 'last', 'isempty', 'any', 'all', 'IN', 'INDEX', 'JOIN',
         'getpath', 'paths', 'leaf_paths', 'tostream', 'fromstream', 'truncate_stream', 'pick',
         'input', 'label', 'foreach', 'reduce', 'until', 'splits', 'scan', 'match', 'gsub', 'sub'}

TEMPLATES = r'''
.
.a
.a.b.c
.[0]
.[-1]
.[1:]
.[-2:]
.[:-1]
.[1:2]
.[0.5]
.[1.7:2.2]
.["a"]
.a?
.[]?
..
.[0] = 9
.[5] = 9
.a = 9
.[-1] = 9
.[1:] = ["x"]
.[1:2] |= ["x","y"]
.[] |= .+1
.[] += 1
.[]? //= 7
.a += 1
.a //= 3
.. |= (numbers? + 1 // .)
del(.[0])
del(.[-1])
del(.[1:])
del(.[0,2])
del(.a)
del(.[]?)
del(..|select(. == null))
delpaths([[0],[1]])
to_entries
from_entries
with_entries(.value |= tostring)
[paths]
[paths(type == "number")]
[leaf_paths]
[path(..)]
[..]
[tostream]
fromstream(tostream)
[tostream] | fromstream(.[])
[1|truncate_stream([[0],1],[[1,0],2],[[1,0]],[[1]])]
getpath(["a","b"])
getpath([0,"a"])
setpath(["a","b"]; 1)
setpath([0]; 1)
pick(.a)
pick(.[1])
pick(.a.b)
keys
keys_unsorted
has("a")
has(0)
in({"a":1})
map(.+1)
map_values(.+1)
map_values(empty)
add
add(.[]?)
join(",")
join("")
flatten
flatten(1)
flatten(0)
group_by(.)
group_by(type)
unique
unique_by(type)
sort
sort_by(type, .)
sort_by(-.)
min
max
min_by(.)
max_by(.)
any
all
any(. == 1)
all(type == "number")
isempty(.[]?)
first(.[]?)
last(.[]?)
nth(1; .[]?)
first
last
nth(1)
limit(2; .[]?)
limit(0; .[]?)
limit(-1; .[]?)
skip(1; .[]?)
until(. == null or length < 2; .[1:])
[while(length > 0; .[1:])]
[repeat(.[1:]; length > 0)]?
[recurse(.[]?; . != null)]
[recurse]
indices(1)
indices([1,2])
indices(", ")
index("b")
rindex("b")
index(1)
inside([1,2,3,4])
inside("abcd")
contains([1])
contains("b")
contains({"a":1})
reverse
tojson
tojson | fromjson
tostring
tonumber
toboolean
length
utf8bytelength
type
-.
abs
toarray
trim
ltrim
rtrim
ltrimstr("a")
rtrimstr("c")
trimstr("a")
startswith("a")
endswith("c")
split(",")
split(", *"; null)
split("")
[splits(", *")]
ascii_downcase
ascii_upcase
explode
explode | implode
@text
@json
@html
@uri
@csv
@tsv
@sh
@base64
@base64d
@base32
@base32d
@base64 | @base64d
@base32 | @base32d
@uri "u=\(.)"
@sh "echo \(.)"
@json "v=\(.)"
"x\(.)y"
test("a")
test("A"; "i")
test("a"; "x")
[match("a"; "g") | .offset]
[match("(?<x>a)|b"; "g") | .captures]
[match(""; "g") | .offset]
capture("(?<n>[0-9]+)")
[scan("[a-z]+")]
[scan("(a)(b)?")]
sub("a"; "X")
gsub("a"; "X")
gsub(""; "-")
gsub("(?<c>[a-z])"; "\(.c)\(.c)")
gsub("^"; ">")
gsub("$"; "<")
sub("(?<x>b)"; "[\(.x)]"; "g")
ascii
implode
@base32d | explode
tojson | ascii_downcase
fromjson
todate
fromdate
fromdateiso8601
todateiso8601
dateadd("seconds"; 1)
date
gmtime
gmtime | mktime
gmtime | todate
localtime | mktime
strptime("%Y-%m-%dT%H:%M:%SZ")
strptime("%Y-%m-%dT%H:%M:%SZ") | mktime
strptime("%Y-%m-%dT%H:%M:%SZ") | strftime("%A, %B %d, %Y %j %U %w")
strftime("%Y-%m-%dT%H:%M:%SZ")
strftime("%s %Z %z %e %C %y %G %V %u")
strflocaltime("%H:%M:%S %Z")
mktime
floor
ceil
round
trunc
fabs
sqrt
pow(.; 2)
log
log2
exp10
significand
logb
gamma
lgamma
tgamma
frexp
modf
ldexp(.; 2)
scalb(.; 2)
scalbln(.; 2)
nearbyint
rint
drem(.; 3)
fmod(.; 3)
copysign(.; -1)
isinfinite
isnan
isnormal
isvalid(.[])
infinite
nan | isnan
[.[]?] | sort
[.[]?|numbers] | add / length
[.[]? | tostring]
[.[]? | type]
[.[]? | length]
[.[]? | tojson]
. as [$a, $b] | [$a, $b]
. as {a: $x} | $x
. as {$a, b: [$c]} | [$a, $c]
.[] as [$a] ?// $a | $a
. as [$a] ?// {a: $a} ?// $a | $a
reduce .[]? as $x (0; . + 1)
foreach .[]? as $x (0; . + 1; [$x, .])
foreach .[]? as $x (0; . + 1)
label $f | .[]? | ., break $f
try error catch .
try error("x") catch .
try error(null) catch .
try error({"a":1}) catch .a
(.[]? | error)? // "none"
.[] as $x | $x
[.[]?] == .
. == .
. < [1]
[.] | inside([[1]])
getpath(["a"]) = 5
[limit(3; repeat(1))]
[range(3)]
[range(.)]?
[range(0; 5; 2)]
[range(5; 0; -2)]
[range(0; 1; 0.25)]
[.[]? | numbers] | [min, max]
combinations
[combinations(2)]
transpose
walk(if type == "number" then . + 1 else . end)
walk(if type == "array" then sort else . end)
env | type
$ENV | type
splits("a")
input_line_number | type
@base64d | utf8bytelength
tojson | utf8bytelength
getpath(["a",0,"b"])
paths(..) | tostring
[paths] | length
[..|numbers]
getpath([])
to_entries | from_entries
with_entries(select(.value != null))
del(.. | nulls)
INDEX(.a)
[.[]? | {a: .}] | INDEX(.a)
IN(1, 2)
IN(.[]?; 1, 2)
[splits("")]
ascii(65)
"\(1, 2)-\(3, 4)"
{(.[]? | tostring): 1}
{a: (1, 2)}
[.[]? | objects]
[.[]? | iterables]
[.[]? | scalars]
.. |= .
tostream | tojson
@json | fromjson
abs | type
tostring | tonumber
[.[]?] | implode
'''.strip('\n').split('\n')

BINOPS = ['+', '-', '*', '/', '%', '==', '!=', '<', '<=', '>', '>=', 'and', 'or', '//']
VALS = ['null', 'true', 'false', '0', '-0', '1', '-1', '2', '0.5', '3.7', '1e300', '-1e300', '"a"',
        '"ab"', '""', '[]', '[1,2]', '[1,[2]]', '[2,1,2]', '{}', '{"a":1}', '{"a":{"b":1}}', 'nan',
        'infinite', '-infinite']

NUMS = ['1.0', '1.000', '1e2', '1E2', '100000000000000000000', '1.7976931348623157e308', '5e-324',
        '1e-400', '1e400', '-1e400', '-0.0', '0.1', '3.141592653589793238462643383279', '12345678901234567890',
        '9007199254740993', '-9007199254740993', '0.30000000000000004', '1.5e-7', '123456789012', '1e-7',
        '[1.10, 2.0, 1e1000]', '{"a": 1.000000000000000000001}', '100000000000000000000000000001']
NUMTPL = ['.', '. + 0', 'tostring', 'tojson', '[.]', '{a: .}', '. == 1', '-.', '. * 1', 'floor', 'abs',
          '.[]?', 'map(.)?', 'tostring | tonumber', '[., .] | unique', 'sort?', '. < 2', 'tojson | fromjson',
          'tostring | length', '@text', 'getpath([])', 'ceil', 'round', 'trunc', 'significand', 'logb']


def sub_prog(exprs):
    parts = []
    for k, e in enumerate(exprs):
        parts.append('"<<C:%d>>", (try (%s) catch "<<E>>")' % (k, e))
    return ', '.join(parts)


def main():
    jq = sys.argv[1]
    bl = json.loads(subprocess.run([jq, '-nc', '[builtins] | flatten'], capture_output=True, text=True,
                                   check=True).stdout)
    cases = []
    inputs = '\n'.join(INPUTS) + '\n'
    for b in sorted(set(bl)):
        name, ar = b.rsplit('/', 1)
        ar = int(ar)
        if b in SKIP or name.startswith('_') or name.startswith('$'):
            continue
        if ar == 0:
            exprs = [name]
        elif ar == 1:
            exprs = ['%s(%s)' % (name, a) for a in ARGS1]
        elif ar == 2:
            exprs = ['%s(%s; %s)' % (name, a, b2) for a, b2 in itertools.product(ARGS2, ARGS2)]
        elif ar == 3:
            exprs = ['%s(%s; %s; %s)' % (name, a, b2, c) for a, b2, c in itertools.product(ARGS3, ARGS3, ARGS3)]
        else:
            exprs = ['%s(%s)' % (name, '; '.join(random.choice(ARGS3) for _ in range(ar)))
                     for _ in range(60)]
        if os.environ.get('JQ_GEN_LIGHT') and name in ('until', 'repeat', 'combinations', 'jn', 'yn'):
            continue
        split = name in SPLIT
        if split:
            for k, e in enumerate(exprs):
                cases.append({'id': 'b:%s#%d' % (b, k), 'exprs': [e], 'prog': sub_prog([e]), 'inputs': inputs,
                              'split': True})
        else:
            cases.append({'id': 'b:%s' % b, 'exprs': exprs, 'prog': sub_prog(exprs), 'inputs': inputs,
                          'split': False})
    for i, t in enumerate(TEMPLATES):
        t = t.strip()
        if not t:
            continue
        cases.append({'id': 't:%03d' % i, 'exprs': [t], 'prog': sub_prog([t]), 'inputs': inputs, 'split': False})
    for op in BINOPS:
        exprs = ['(%s) %s (%s)' % (a, op, b2) for a, b2 in itertools.product(VALS, VALS)]
        cases.append({'id': 'op:%s' % op, 'exprs': exprs, 'prog': sub_prog(exprs), 'inputs': None, 'split': False})
    # number literal handling: compare jq versions with each other
    numin = '\n'.join(NUMS) + '\n'
    for i, t in enumerate(NUMTPL):
        cases.append({'id': 'num:%02d' % i, 'exprs': [t], 'prog': sub_prog([t]), 'inputs': numin, 'split': False,
                      'jq_only': True})
    json.dump({'inputs': INPUTS, 'nums': NUMS, 'cases': cases}, sys.stdout)
    print('cases: %d' % len(cases), file=sys.stderr)


if __name__ == '__main__':
    main()
