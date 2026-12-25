#!/bin/bash
# mixca.sh start | <label> <acme.sh src> <outdir>
# start: a second pebble (ACME on :14001 as 127.0.0.1, so that acme.sh keeps
#   its account apart: the CA dir name has no port; management on :15001) next to the
#   one env.sh started, sharing its DNS and validation ports.
# run: certs from both CAs in one home, interleaved by name; --renew-all
#   --force and --cron must keep every cert on its own CA; directory GETs
#   per CA are counted from the pebble logs.
set -u
if [ "$1" = start ]; then
  cd /opt/pebble/src
  sed 's/:14000/:14001/; s/:15000/:15001/' test/config/pebble-config.json >/opt/pebble/pebble2.json
  PEBBLE_VA_NOSLEEP=1 PEBBLE_WFE_NONCEREJECT=0 PEBBLE_AUTHZREUSE=0 \
    nohup ../pebble.bin -config /opt/pebble/pebble2.json -dnsserver 127.0.0.1:8053 -strict >../pebble2.log 2>&1 &
  for i in $(seq 30); do curl -ksf https://localhost:14001/dir >/dev/null && break; sleep 1; done
  curl -ksf https://localhost:15001/roots/0 >/opt/pebble/ca2root0.pem
  echo "pebble 2: $(openssl x509 -noout -subject -in /opt/pebble/ca2root0.pem)"
  exit 0
fi
label=$1 src=$2 out=$3
mkdir -p "$out"; home=$(mktemp -d /tmp/le.XXXXXX); log=$out/log.txt sum=$out/summary.txt
export HTTPS_INSECURE=1
acme() { timeout 900 bash "$src/acme.sh" --home "$home" --config-home "$home" "$@" >>"$log" 2>&1; }
CA1=https://localhost:14000/dir CA2=https://127.0.0.1:14001/dir
acme --set-default-ca --server $CA1
acme --register-account -m acme@example.test --server $CA1
acme --register-account -m acme@example.test --server $CA2
for n in a b c d e f; do
  case $n in a | c | e) s=$CA1 ;; *) s=$CA2 ;; esac
  acme --issue --standalone --httpport 5002 -d $n.mix.example.test --server $s
done
caof() { # which CA's root the cert chains to
  local d; d=$(ls -d "$home"/$1.mix.example.test*)
  if openssl verify -CAfile /opt/pebble/root0.pem -untrusted "$d/ca.cer" "$d/$1.mix.example.test.cer" >/dev/null 2>&1 ||
    openssl verify -CAfile /opt/pebble/root1.pem -untrusted "$d/ca.cer" "$d/$1.mix.example.test.cer" >/dev/null 2>&1; then echo CA1
  elif openssl verify -CAfile /opt/pebble/ca2root0.pem -untrusted "$d/ca.cer" "$d/$1.mix.example.test.cer" >/dev/null 2>&1; then echo CA2
  else echo none; fi
}
ser() { openssl x509 -noout -serial -in "$(ls -d "$home"/$1.mix.example.test*)/$1.mix.example.test.cer" | cut -d= -f2; }
state() { local o="" n; for n in a b c d e f; do o="$o $n:$(caof $n)"; done; echo "$o"; }
rec() { printf '%-5s %-22s rc=%-3s %s\n' "$label" "$1" "$2" "$3" | tee -a "$sum"; }
rec issued 0 "$(state)"
for step in "--renew-all --force" "--cron"; do
  declare -A b; for n in a b c d e f; do b[$n]=$(ser $n); done
  l1=$(wc -l </opt/pebble/pebble.log); l2=$(wc -l </opt/pebble/pebble2.log)
  acme $step; rc=$?
  ch=""; for n in a b c d e f; do [ "$(ser $n)" != "${b[$n]}" ] && ch="$ch$n"; done
  g1=$(tail -n +"$((l1 + 1))" /opt/pebble/pebble.log | grep -c 'GET /dir ')
  g2=$(tail -n +"$((l2 + 1))" /opt/pebble/pebble2.log | grep -c 'GET /dir ')
  o1=$(tail -n +"$((l1 + 1))" /opt/pebble/pebble.log | grep -c 'POST /order-plz')
  o2=$(tail -n +"$((l2 + 1))" /opt/pebble/pebble2.log | grep -c 'POST /order-plz')
  rec "${step// /}" $rc "renewed=[${ch:-none}] now:$(state) | CA1 dir GETs=$g1 orders=$o1, CA2 dir GETs=$g2 orders=$o2"
done
