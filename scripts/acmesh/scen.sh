#!/bin/bash
# scen.sh <label> <acme.sh src dir> <shell: bash|dash|busybox|mksh> <fetcher: curl|wget|wget2|bbwget> <outdir> [existing home] [stages]
# Runs a real certificate lifecycle against the local pebble (strict) and
# checks the files acme.sh leaves behind, one summary line per step.
set -u
label=$1 src=$2 shl=$3 fx=$4 out=$5 home=${6:-} stages=${7:-all}
mkdir -p "$out"
[ -n "$home" ] || home=$(mktemp -d /tmp/le.XXXXXX)
log=$out/log.txt sum=$out/summary.txt
S=https://localhost:14000/dir
P=/opt/pebble
export HTTPS_INSECURE=1
unset ACME_USE_WGET
X=
case $fx in
curl) ;;
wget) X=/opt/fx/wget: ; export ACME_USE_WGET=1 ;;
wget2) X=/opt/fx/wget2: ; export ACME_USE_WGET=1 ;;
bbwget) X=/opt/fx/bbwget: ; export ACME_USE_WGET=1 ;;
esac
SH=$shl
[ "$shl" = busybox ] && SH="busybox sh"
echo "$home" >"$out/home"

acme() {
  echo "### $(date +%T) acme.sh $*" >>"$log"
  # shellcheck disable=SC2086
  PATH="$X$PATH" timeout 300 $SH "$src/acme.sh" --home "$home" --config-home "$home" "$@" >>"$log" 2>&1
}
rec() { printf '%-6s %-7s %-6s %-16s rc=%-3s %s\n' "$label" "$shl" "$fx" "$1" "$2" "$3" | tee -a "$sum"; }
dirof() { if [ -d "$home/${1}_ecc" ]; then echo "$home/${1}_ecc"; else echo "$home/$1"; fi; }
serial() { openssl x509 -noout -serial -in "$1" 2>/dev/null | cut -d= -f2; }
rootcn() { openssl x509 -noout -subject -nameopt multiline -in "$P/root$1.pem" | sed -n 's/^ *commonName *= *//p'; }
# chk <domain> <root index>: files exist, chain verifies to that root, fullchain = cert + ca, key matches
chk() {
  local d=$1 r=$2 dir
  dir=$(dirof "$d")
  for f in "$d.cer" "$d.key" ca.cer fullchain.cer; do
    [ -s "$dir/$f" ] || { echo "missing:$f"; return 1; }
  done
  openssl verify -CAfile "$P/root$r.pem" -untrusted "$dir/ca.cer" "$dir/$d.cer" >/dev/null 2>&1 || {
    local o=0; [ "$r" = 0 ] && o=1
    if openssl verify -CAfile "$P/root$o.pem" -untrusted "$dir/ca.cer" "$dir/$d.cer" >/dev/null 2>&1; then echo "chains-to-root$o-not-root$r"; else echo "verify-fail"; fi
    return 1
  }
  diff <(cat "$dir/$d.cer" "$dir/ca.cer" | grep -v '^$') <(grep -v '^$' "$dir/fullchain.cer") >/dev/null || { echo "fullchain!=cert+ca"; return 1; }
  [ "$(openssl x509 -noout -pubkey -in "$dir/$d.cer" | openssl sha256)" = "$(openssl pkey -pubout -in "$dir/$d.key" 2>/dev/null | openssl sha256)" ] || { echo "key-mismatch"; return 1; }
  local kt days
  kt=$(openssl x509 -noout -text -in "$dir/$d.cer" | grep -m1 -o -E 'Public-Key: \([0-9]+ bit\)' | grep -o -E '[0-9]+')
  days=$(( ($(date -d "$(openssl x509 -noout -enddate -in "$dir/$d.cer" | cut -d= -f2)" +%s) - $(date -d "$(openssl x509 -noout -startdate -in "$dir/$d.cer" | cut -d= -f2)" +%s)) / 86400 ))
  echo "ok serial=$(serial "$dir/$d.cer" | cut -c1-10) key=$kt days=$days"
}
step() { # step <name> <chk domain> <root> -- acme args
  local name=$1 d=$2 r=$3; shift 4
  local t0=$SECONDS rc c
  acme "$@"; rc=$?
  c=$( [ "$d" = - ] && echo "-" || chk "$d" "$r")
  rec "$name" "$rc" "$c ($((SECONDS - t0))s)"
}

ver=$(PATH="$X$PATH" $SH "$src/acme.sh" --version 2>&1 | tail -1)
rec version 0 "$ver"
ALT=$(rootcn 1)

if [ "$stages" = all ]; then
  acme --set-default-ca --server "$S"; rec set-default-ca $? ""
  acme --register-account -m acme@example.test; rec register $? ""
  step issue-http h1.example.test 0 -- --issue --standalone --httpport 5002 -d h1.example.test
  step issue-rsa h2.example.test 0 -- --issue --standalone --httpport 5002 -d h2.example.test --keylength 2048
  step issue-dns-wild w.example.test 0 -- --issue --dns dns_ctst --dnssleep 1 -d w.example.test -d '*.w.example.test'
  step issue-san s.example.test 0 -- --issue --standalone --httpport 5002 -d s.example.test -d s2.example.test -d s3.example.test
  sans=$(openssl x509 -noout -ext subjectAltName -in "$(dirof s.example.test)/s.example.test.cer" 2>/dev/null | grep -o 'DNS:' | wc -l)
  rec san-count 0 "sans=$sans"
  step issue-altchain c.example.test 1 -- --issue --standalone --httpport 5002 -d c.example.test --preferred-chain "$ALT"
  step issue-profile p.example.test 0 -- --issue --standalone --httpport 5002 -d p.example.test --cert-profile shortlived
  mkdir -p "$home/inst"
  acme --install-cert -d h1.example.test --cert-file "$home/inst/cert.pem" --key-file "$home/inst/key.pem" \
    --fullchain-file "$home/inst/fullchain.pem" --ca-file "$home/inst/ca.pem" --reloadcmd "echo reload >>$home/inst/reload.log"
  rc=$?
  rec install-cert $rc "same=$(cmp -s "$home/inst/cert.pem" "$(dirof h1.example.test)/h1.example.test.cer" && echo y || echo n) reloads=$(wc -l <"$home/inst/reload.log" 2>/dev/null || echo 0)"
fi

if [ "$stages" = all ] || [ "$stages" = renew ]; then
  declare -A before
  for d in h1 h2 s c p w; do before[$d]=$(serial "$(dirof $d.example.test)/$d.example.test.cer"); done
  r0=$(wc -l <"$home/inst/reload.log" 2>/dev/null || echo 0)
  step renew-force h1.example.test 0 -- --renew -d h1.example.test --force
  rec renew-install 0 "installed-new=$(cmp -s "$home/inst/cert.pem" "$(dirof h1.example.test)/h1.example.test.cer" && echo y || echo n) reloads=$r0->$(wc -l <"$home/inst/reload.log" 2>/dev/null || echo 0)"
  acme --cron; rc=$?
  rec cron $rc "reloads=$(wc -l <"$home/inst/reload.log" 2>/dev/null || echo 0)"
  acme --renew-all --force; rc=$?
  line=""
  for d in h2 s c p w; do
    r=0; [ $d = c ] && r=1
    a=$(serial "$(dirof $d.example.test)/$d.example.test.cer")
    line="$line $d:$([ -n "$a" ] && [ "$a" != "${before[$d]}" ] && echo new || echo SAME)/$(chk $d.example.test $r | cut -d' ' -f1,4-)"
  done
  rec renew-all $rc "$line"
  acme --list >"$out/list.txt" 2>&1; rec list $? "$(grep -c example.test "$out/list.txt") rows"
  ws=$(serial "$(dirof w.example.test)/w.example.test.cer")
  acme --revoke -d w.example.test; rc=$?
  st=$(curl -ksf "https://localhost:15000/cert-status-by-serial/$(echo "$ws" | tr 'A-F' 'a-f' | sed 's/^0*//')" | tr -d '\n ' | cut -c1-80)
  rec revoke $rc "pebble:$st"
  acme --remove -d w.example.test; rc=$?
  rec remove $rc "listed=$(PATH="$X$PATH" $SH "$src/acme.sh" --home "$home" --config-home "$home" --list 2>/dev/null | grep -c '^w.example.test')"
fi
