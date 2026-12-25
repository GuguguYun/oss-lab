#!/usr/bin/env bash
# Memory and time of lzip compression at level 9 (128 MiB members) for ouch base / head,
# next to ouch's existing multi-threaded xz at level 9 and plzip -9 on the same input.
. "$(dirname "$0")/ab-lib.sh"
head -c $((384*1024*1024)) linux.tar > in384.tar
echo "input $(stat -c %s in384.tar) bytes, $(nproc) cpus, physical cores: $(lscpu -p=core | grep -v '^#' | sort -u | wc -l)"
case_add "compress 384 MiB -> .lz level 9" 'rm -f l9-@SIDE@.lz' '@BIN@ compress -y -q --level 9 in384.tar l9-@SIDE@.lz'
case_add "compress 384 MiB -> .lz level 6" 'rm -f l6-@SIDE@.lz' '@BIN@ compress -y -q in384.tar l6-@SIDE@.lz'
case_add "compress 384 MiB -> .xz level 9 (unchanged)" 'rm -f x9-@SIDE@.xz' '@BIN@ compress -y -q --level 9 in384.tar x9-@SIDE@.xz'
run_cases
for f in l9-base.lz l9-head.lz l6-base.lz l6-head.lz x9-base.xz; do echo "size $f $(stat -c %s $f)"; done
lzip -t l9-head.lz && lzip -t l6-head.lz && echo "lzip -t: head files ok"
/usr/bin/time -f "plzip -9: %e s, max RSS %M KiB" plzip -9 -c in384.tar > ref9.lz; echo "size plzip -9 $(stat -c %s ref9.lz)"
/usr/bin/time -f "plzip -6: %e s, max RSS %M KiB" plzip -6 -c in384.tar > ref6.lz; echo "size plzip -6 $(stat -c %s ref6.lz)"
