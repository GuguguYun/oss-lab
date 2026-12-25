#!/bin/bash
# plug.sh <label> <acme.sh src> <outdir>: dns-01 through a real DNS server's
# acme.sh plugin (settings from /opt/dnsenv.sh), pebble validating against it.
# After each issue the records left at the challenge names are listed; a
# "foreign" TXT value put there beforehand (another client's challenge)
# must survive.
set -u
label=$1 src=$2 out=$3
. /opt/dnsenv.sh
mkdir -p "$out"; home=$(mktemp -d /tmp/le.XXXXXX); log=$out/log.txt sum=$out/summary.txt
P=/opt/pebble
export HTTPS_INSECURE=1
acme() { echo "### $(date +%T) acme.sh $*" >>"$log"; timeout 300 bash "$src/acme.sh" --home "$home" --config-home "$home" "$@" >>"$log" 2>&1; }
rec() { printf '%-5s %-15s %-14s rc=%-3s %s\n' "$label" "$PLUGIN" "$1" "$2" "$3" | tee -a "$sum"; }
dirof() { if [ -d "$home/${1}_ecc" ]; then echo "$home/${1}_ecc"; else echo "$home/$1"; fi; }
chk() {
  local d=$1 dir; dir=$(dirof "$d")
  [ -s "$dir/$d.cer" ] || { echo nocert; return 1; }
  openssl verify -CAfile "$P/root0.pem" -untrusted "$dir/ca.cer" "$dir/$d.cer" >/dev/null 2>&1 || { echo verify-fail; return 1; }
  echo "ok serial=$(openssl x509 -noout -serial -in "$dir/$d.cer" | cut -d= -f2 | cut -c1-10)"
}
txts() { local n o=; for n in "$@"; do o="$o $n=[$(dig +short @127.0.0.1 "_acme-challenge.$n" TXT | tr -d '"' | sed 's/^\(.\{10\}\).*/\1/' | sort | tr '\n' ' ' | sed 's/ $//')]"; done; echo "$o"; }
foreign() { # put one extra TXT value at _acme-challenge.$1 through the server's own interface
  local n=_acme-challenge.$1 v=$2
  case $PLUGIN in
  dns_nsupdate) printf 'server 127.0.0.1\nupdate add %s. 60 TXT "%s"\nsend\n' "$n" "$v" | nsupdate -k "$NSUPDATE_KEY" ;;
  dns_knot) printf 'server 127.0.0.1\nkey %s\nzone example.test.\nupdate add %s. 60 TXT "%s"\nsend\n' "$KNOT_KEY" "$n" "$v" | knsupdate ;;
  dns_pdns) curl -sf -X PATCH -H "X-API-Key: $PDNS_Token" "$PDNS_Url/api/v1/servers/localhost/zones/example.test." \
      -d "{\"rrsets\":[{\"name\":\"$n.\",\"type\":\"TXT\",\"ttl\":60,\"changetype\":\"REPLACE\",\"records\":[{\"content\":\"\\\"$v\\\"\",\"disabled\":false}]}]}" ;;
  dns_nsd) echo "$n. 300 IN TXT \"$v\"" >>"$Nsd_ZoneFile"; sudo nsd-control reload example.test >/dev/null ;;
  dns_technitium) curl -sf "$Technitium_Server/api/zones/records/add?token=$Technitium_Token&domain=$n&type=TXT&text=$v" >/dev/null ;;
  esac
  sleep 1
}
rec version 0 "$(bash "$src/acme.sh" --version | tail -1)"
acme --set-default-ca --server https://localhost:14000/dir
acme --register-account -m acme@example.test >/dev/null
foreign "w$label.example.test" "foreign-$label"
rec foreign-before 0 "$(txts "w$label.example.test")"
acme --issue --dns "$PLUGIN" --dnssleep 3 -d "w$label.example.test" -d "*.w$label.example.test"
rec issue-wild $? "$(chk "w$label.example.test") left:$(txts "w$label.example.test")"
acme --issue --dns "$PLUGIN" --dnssleep 3 -d "m1$label.example.test" -d "m2$label.example.test" -d "a.b.m3$label.example.test"
rec issue-multi $? "$(chk "m1$label.example.test") left:$(txts "m1$label.example.test" "m2$label.example.test" "a.b.m3$label.example.test")"
acme --renew -d "w$label.example.test" --force
rec renew-wild $? "$(chk "w$label.example.test") left:$(txts "w$label.example.test")"

# Two hosts, one name: host A adds its value and waits 25 s before asking
# for validation; host B, starting 3 s later, issues for the same name and
# cleans up in the meantime. A must still find its own value.
hA=$(mktemp -d /tmp/le.XXXXXX); hB=$(mktemp -d /tmp/le.XXXXXX)
acmeh() { local h=$1; shift; echo "### $(date +%T) [$(basename $h)] acme.sh $*" >>"$log"; timeout 300 bash "$src/acme.sh" --home "$h" --config-home "$h" "$@" >>"$log.$(basename $h)" 2>&1; }
for h in "$hA" "$hB"; do acmeh "$h" --set-default-ca --server https://localhost:14000/dir; acmeh "$h" --register-account -m acme@example.test; done
n=two$label.example.test
( acmeh "$hA" --issue --dns "$PLUGIN" --dnssleep 25 -d "$n"; echo $? >"$out/hostA.rc" ) &
sleep 3
acmeh "$hB" --issue --dns "$PLUGIN" --dnssleep 3 -d "$n" -d "b.$n"; rcB=$?
left=$(txts "$n")
wait
rcA=$(cat "$out/hostA.rc")
errA=$(grep -o -E 'Verify error[^"]*' "$log.$(basename "$hA")" | head -1 | cut -c1-90)
rec two-hosts "$rcA" "hostA=$([ "$rcA" = 0 ] && echo issued || echo FAILED) hostB=$([ "$rcB" = 0 ] && echo issued || echo FAILED) at-name-after-B:${left} ${errA}"
