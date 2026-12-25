#!/bin/bash
# ntfytest.sh setup | <label> <acme.sh src> <outdir>
# setup: ntfy server (auth on: everyone may write "open*", the rest needs a
#   token) on 127.0.0.1:8080, and nginx on 127.0.0.1:8091 standing in for
#   Cloudflare Access: 403 unless the service token headers are right.
# run: acme.sh's ntfy notify hook against both; what ntfy stored is read back.
set -u
if [ "$1" = setup ]; then
  set -e
  mkdir -p /tmp/ntfy-lib && chmod 777 /tmp/ntfy-lib
  docker run -d --name ntfy -v /tmp/ntfy-lib:/var/lib/ntfy -p 127.0.0.1:8080:80 -e NTFY_AUTH_FILE=/var/lib/ntfy/auth.db \
    -e NTFY_AUTH_DEFAULT_ACCESS=deny-all -e NTFY_BASE_URL=http://127.0.0.1:8080 binwiederhier/ntfy:latest serve >/dev/null
  for i in $(seq 30); do curl -sf http://127.0.0.1:8080/v1/health >/dev/null && break; sleep 1; done
  curl -sf http://127.0.0.1:8080/v1/health >/dev/null || { docker logs ntfy 2>&1 | tail -20; exit 1; }
  docker exec -e NTFY_PASSWORD=acmepw ntfy ntfy user add --role=admin acme >/dev/null
  docker exec ntfy ntfy access everyone 'open*' rw >/dev/null
  tok=$(docker exec ntfy ntfy token add acme 2>&1 | grep -o 'tk_[A-Za-z0-9]*' | head -1)
  echo "$tok" >/opt/ntfy.token
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq nginx >/dev/null
  sudo tee /etc/nginx/conf.d/cfaccess.conf >/dev/null <<'NG'
log_format cfa '$status id=[$http_cf_access_client_id] auth=[$http_authorization] title=[$http_title] prio=[$http_priority] leak=[$http_x_leak] $request';
server {
  listen 127.0.0.1:8091;
  access_log /var/log/nginx/cfa.log cfa;
  location / {
    if ($http_cf_access_client_id != "svc.access") { return 403 "Forbidden by Access"; }
    if ($http_cf_access_client_secret != "svcsecret") { return 403 "Forbidden by Access"; }
    proxy_pass http://127.0.0.1:8080;
  }
}
NG
  sudo systemctl restart nginx
  echo "ntfy: $(curl -s http://127.0.0.1:8080/v1/health) token: ${tok:0:5}..."
  exit 0
fi
label=$1 src=$2 out=$3
mkdir -p "$out"; log=$out/log.txt sum=$out/summary.txt
TOK=$(cat /opt/ntfy.token)
rec() { printf '%-5s %-22s rc=%-3s %s\n' "$label" "$1" "$2" "$3" | tee -a "$sum"; }
last() { # what ntfy stored last on a topic
  curl -s -H "Authorization: Bearer $TOK" "http://127.0.0.1:8080/$1/json?poll=1" |
    python3 -c 'import json,sys
ms=[json.loads(l) for l in sys.stdin if l.strip()]
if not ms: print("stored=0")
else:
  m=ms[-1]; print("stored=%d title=%r priority=%s tags=%s" % (len(ms), m.get("title"), m.get("priority",3), ",".join(m.get("tags",[]))))'
}
setnotify() { # home, then env assignments
  local h=$1; shift
  echo "### $(date +%T) set-notify $*" >>"$log"
  env "$@" bash "$src/acme.sh" --home "$h" --config-home "$h" --set-notify --notify-hook ntfy >>"$log" 2>&1
}
send() { # status, then env assignments: the core notify call, as after a renewal
  local st=$1; shift
  echo "### $(date +%T) _send_notify status $st $*" >>"$log"
  env ACCOUNT_CONF_PATH="$(mktemp -d /tmp/le.XXXXXX)/account.conf" "$@" bash "$src/acme.sh" _send_notify "Renew x.example.test" "status $st" ntfy "$st" >>"$log" 2>&1
}
cfa() { sudo tail -n 1 /var/log/nginx/cfa.log | cut -d' ' -f1; }
h=$(mktemp -d /tmp/le.XXXXXX)
setnotify "$h" NTFY_URL=http://127.0.0.1:8080 NTFY_TOPIC=open-a-$label; rec "open topic" $? "$(last open-a-$label)"
for st in 1 2; do send $st NTFY_URL=http://127.0.0.1:8080 NTFY_TOPIC=open-s$st-$label; rec "status $st" $? "$(last open-s$st-$label)"; done
h=$(mktemp -d /tmp/le.XXXXXX)
setnotify "$h" NTFY_URL=http://127.0.0.1:8080 NTFY_TOPIC=secret-t-$label NTFY_TOKEN=$TOK; rec "token" $? "$(last secret-t-$label)"
h=$(mktemp -d /tmp/le.XXXXXX)
setnotify "$h" NTFY_URL=http://127.0.0.1:8091 NTFY_TOPIC=open-cf-$label; rec "Access, no service token" $? "proxy=$(cfa) $(last open-cf-$label)"
h=$(mktemp -d /tmp/le.XXXXXX)
setnotify "$h" NTFY_URL=http://127.0.0.1:8091 NTFY_TOPIC=secret-cf-$label NTFY_TOKEN=$TOK NTFY_ACCESS_CLIENT_ID=svc.access NTFY_ACCESS_CLIENT_SECRET=svcsecret
rec "Access + token" $? "proxy=$(cfa) $(last secret-cf-$label)"
# the second time from the saved account.conf only
setnotify "$h"; rec "Access, saved settings" $? "proxy=$(cfa) $(last secret-cf-$label)"
send 1 NTFY_URL=http://127.0.0.1:8091 NTFY_TOPIC=open-cf1-$label NTFY_ACCESS_CLIENT_ID=svc.access NTFY_ACCESS_CLIENT_SECRET=svcsecret
rec "Access, status 1" $? "proxy=$(cfa) $(last open-cf1-$label)"
h=$(mktemp -d /tmp/le.XXXXXX)
setnotify "$h" NTFY_URL=http://127.0.0.1:8091 NTFY_TOPIC=open-half-$label NTFY_ACCESS_CLIENT_ID=svc.access
rec "Access, id only" $? "proxy=$(cfa) $(last open-half-$label) err=$(grep -o 'needs both[^.]*' "$log" | tail -1)"
grep -n 'NTFY_ACCESS' "$h/account.conf" | sed 's/=.*/=.../' | tr '\n' ' ' | sed "s/^/$label account.conf: /" | tee -a "$sum"; echo | tee -a "$sum"
