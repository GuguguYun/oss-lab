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
export HTTPS_INSECURE=1
rec() { printf '%-5s %-34s rc=%-3s %s\n' "$label" "$1" "$2" "$3" | tee -a "$sum"; }
last() { # what ntfy stored last on a topic
  curl -s -H "Authorization: Bearer $TOK" "http://127.0.0.1:8080/$1/json?poll=1" |
    python3 -c 'import json,sys
ms=[json.loads(l) for l in sys.stdin if l.strip()]
if not ms: print("stored=0")
else:
  m=ms[-1]; print("stored=%d title=%r priority=%s tags=%s" % (len(ms), (m.get("title") or "")[:34] or None, m.get("priority",3), ",".join(m.get("tags",[])) or "-"))'
}
cfa() { sudo tail -n 1 /var/log/nginx/cfa.log | cut -d' ' -f1; }
acmeh() { # home, then env assignments, then --, then acme.sh arguments
  local h=$1; shift; local e=()
  while [ "$1" != -- ]; do e+=("$1"); shift; done; shift
  echo "### $(date +%T) [$(basename "$h")] ${e[*]} acme.sh $*" >>"$log"
  env "${e[@]}" bash "$src/acme.sh" --home "$h" --config-home "$h" "$@" >>"$log" 2>&1
}
newhome() { local h; h=$(mktemp -d /tmp/le.XXXXXX); acmeh "$h" -- --set-default-ca --server https://localhost:14000/dir; acmeh "$h" -- --register-account -m acme@example.test; echo "$h"; }
# A renewal that fails (port 80 stand-in 5002 taken) and a cron run with nothing due, notify level 3
lifecycle() { # home topic proxy-check
  local h=$1 t=$2 d=n$RANDOM.example.test
  acmeh "$h" -- --issue --standalone --httpport 5002 -d $d
  python3 -m http.server 5002 --bind 127.0.0.1 >/dev/null 2>&1 & local p=$!; sleep 1
  acmeh "$h" -- --renew -d $d --force; local rc=$?
  kill $p; wait $p 2>/dev/null
  rec "$3renewal error (status 1)" $rc "$([ "$3" ] && echo "proxy=$(cfa) ")$(last $t)"
  acmeh "$h" -- --set-notify --notify-level 3 >/dev/null
  acmeh "$h" -- --cron; rc=$?
  rec "$3cron, all skipped (status 2)" $rc "$([ "$3" ] && echo "proxy=$(cfa) ")$(last $t)"
}
D=http://127.0.0.1:8080 A=http://127.0.0.1:8091
h=$(newhome)
acmeh "$h" NTFY_URL=$D NTFY_TOPIC=open-d-$label -- --set-notify --notify-hook ntfy; rec "direct, no token" $? "$(last open-d-$label)"
lifecycle "$h" open-d-$label ""
h=$(newhome)
acmeh "$h" NTFY_URL=$D NTFY_TOPIC=secret-d-$label NTFY_TOKEN=$TOK -- --set-notify --notify-hook ntfy; rec "direct, token" $? "$(last secret-d-$label)"
h=$(newhome)
acmeh "$h" NTFY_URL=$A NTFY_TOPIC=open-x-$label -- --set-notify --notify-hook ntfy; rec "Access, no service token" $? "proxy=$(cfa) $(last open-x-$label)"
h=$(newhome)
acmeh "$h" NTFY_URL=$A NTFY_TOPIC=open-c-$label NTFY_ACCESS_CLIENT_ID=svc.access NTFY_ACCESS_CLIENT_SECRET=svcsecret -- --set-notify --notify-hook ntfy
rec "Access service token, no ntfy token" $? "proxy=$(cfa) $(last open-c-$label)"
h=$(newhome)
acmeh "$h" NTFY_URL=$A NTFY_TOPIC=secret-c-$label NTFY_TOKEN=$TOK NTFY_ACCESS_CLIENT_ID=svc.access NTFY_ACCESS_CLIENT_SECRET=svcsecret -- --set-notify --notify-hook ntfy
rec "Access service token + ntfy token" $? "proxy=$(cfa) $(last secret-c-$label)"
acmeh "$h" -- --set-notify --notify-hook ntfy; rec "  again, from account.conf only" $? "proxy=$(cfa) $(last secret-c-$label)"
lifecycle "$h" secret-c-$label "  "
h=$(newhome)
acmeh "$h" NTFY_URL=$A NTFY_TOPIC=open-h-$label NTFY_ACCESS_CLIENT_ID=svc.access -- --set-notify --notify-hook ntfy
rec "Access, client id only" $? "$(last open-h-$label) $(grep -o 'needs both[^.]*' "$log" | tail -1)"
echo | tee -a "$sum"
