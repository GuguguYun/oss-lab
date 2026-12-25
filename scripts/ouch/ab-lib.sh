#!/usr/bin/env bash
# Helpers for ouch a/b scripts: alternate the two builds each round, keep every sample,
# print medians, spread and the change. Source it, define cases with `case_add`, call `run_cases`.
set -u
BASE_BIN=$1; HEAD_BIN=$2; W=$3; ROUNDS=${4:-5}
cd "$W"
SAMPLES=$W/samples.tsv
: > "$SAMPLES"
CASES=()

# case_add <name> <prepare cmd> <run cmd>; @BIN@ and @SIDE@ in the commands become the ouch
# binary and "base" / "head". Commands run with sh -c; only the run command is timed.
case_add() { CASES+=("$1|$2|$3"); }

drop_caches() { sync; echo 3 | sudo tee /proc/sys/vm/drop_caches >/dev/null 2>&1 || true; }

one() {
  local name=$1 prep=$2 run=$3 side=$4 bin=$5
  prep=${prep//@BIN@/$bin}; prep=${prep//@SIDE@/$side}
  run=${run//@BIN@/$bin}; run=${run//@SIDE@/$side}
  sh -c "$prep" >/dev/null 2>&1
  local t0 t1
  t0=$(date +%s%N)
  /usr/bin/time -f "%U %S %M" -o /tmp/ab.time sh -c "$run" >/dev/null 2>/tmp/ab.err
  local rc=$?
  t1=$(date +%s%N)
  read -r u s rss < /tmp/ab.time
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$name" "$side" "$(( (t1-t0)/1000000 ))" "$u" "$s" "$rss" "$rc" >> "$SAMPLES"
  [ $rc -eq 0 ] || { echo "FAIL $name $side rc=$rc"; tail -3 /tmp/ab.err; }
}

run_cases() {
  for r in $(seq 1 "$ROUNDS"); do
    for c in "${CASES[@]}"; do
      IFS='|' read -r name prep run <<< "$c"
      if [ $((r % 2)) -eq 1 ]; then
        one "$name" "$prep" "$run" base "$BASE_BIN"; one "$name" "$prep" "$run" head "$HEAD_BIN"
      else
        one "$name" "$prep" "$run" head "$HEAD_BIN"; one "$name" "$prep" "$run" base "$BASE_BIN"
      fi
    done
    echo "round $r done"
  done
  python3 - "$SAMPLES" <<'PY'
import sys, statistics as st, collections
rows=[l.rstrip('\n').split('\t') for l in open(sys.argv[1]) if l.strip()]
d=collections.defaultdict(lambda: collections.defaultdict(list))
order=[]
for name,side,ms,u,s,rss,rc in rows:
    if name not in order: order.append(name)
    d[name][side].append((int(ms),float(u),float(s),int(rss),int(rc)))
print(f"{'case':44} {'base ms (min-max)':>22} {'head ms (min-max)':>22} {'change':>8} {'base/head user s':>17} {'base/head sys s':>16} {'base/head RSS MiB':>18}")
for n in order:
    b=d[n]['base']; h=d[n]['head']
    bm=st.median(x[0] for x in b); hm=st.median(x[0] for x in h)
    fails=sum(1 for x in b+h if x[4]!=0)
    print(f"{n:44} {bm:9.0f} ({min(x[0] for x in b)}-{max(x[0] for x in b)}) {hm:9.0f} ({min(x[0] for x in h)}-{max(x[0] for x in h)}) {100*(hm-bm)/bm:+7.1f}% "
          f"{st.median(x[1] for x in b):7.2f}/{st.median(x[1] for x in h):<7.2f} {st.median(x[2] for x in b):6.2f}/{st.median(x[2] for x in h):<7.2f} "
          f"{st.median(x[3] for x in b)/1024:7.0f}/{st.median(x[3] for x in h)/1024:<7.0f}" + (f"  FAILURES={fails}" if fails else ""))
PY
}
