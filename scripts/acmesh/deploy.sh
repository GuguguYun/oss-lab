#!/bin/bash
# deploy.sh <label> <acme.sh src> <outdir>: deploy hooks against real targets (deployenv.sh)
set -u
label=$1 src=$2 out=$3
mkdir -p "$out"; home=$(mktemp -d /tmp/le.XXXXXX); log=$out/log.txt sum=$out/summary.txt
P=/opt/pebble
export HTTPS_INSECURE=1
acme() { echo "### $(date +%T) acme.sh $*" >>"$log"; timeout 300 bash "$src/acme.sh" --home "$home" --config-home "$home" "$@" >>"$log" 2>&1; }
rec() { printf '%-5s %-18s rc=%-3s %s\n' "$label" "$1" "$2" "$3" | tee -a "$sum"; }
dirof() { if [ -d "$home/${1}_ecc" ]; then echo "$home/${1}_ecc"; else echo "$home/$1"; fi; }
ser() { openssl x509 -noout -serial -in "$(dirof "$1")/$1.cer" 2>/dev/null | cut -d= -f2; }
served() { echo | timeout 5 openssl s_client -connect "$1" -servername "$2" 2>/dev/null | openssl x509 -noout -serial 2>/dev/null | cut -d= -f2; }
same() { [ -n "$1" ] && [ "$1" = "$2" ] && echo "same" || echo "DIFF(acme=${1:0:10} got=${2:0:10})"; }
issue() { acme --issue --standalone --httpport 5002 -d "$1" >/dev/null; }
rec version 0 "$(bash "$src/acme.sh" --version | tail -1)"
acme --set-default-ca --server https://localhost:14000/dir
acme --register-account -m acme@example.test

# haproxy over the stats socket: a new cert, then a renewal of it
d=hp$label.example.test; issue $d
DEPLOY_HAPROXY_PEM_PATH=/etc/haproxy/certs DEPLOY_HAPROXY_HOT_UPDATE=yes DEPLOY_HAPROXY_STATS_SOCKET=UNIX:/run/haproxy/admin.sock \
  acme --deploy -d $d --deploy-hook haproxy
rc=$?; sleep 1; rec haproxy-new $rc "$(same "$(ser $d)" "$(served 127.0.0.1:8443 $d)")"
acme --renew -d $d --force
rc=$?; sleep 1; rec haproxy-renew $rc "$(same "$(ser $d)" "$(served 127.0.0.1:8443 $d)")"
# haproxy over the master CLI
d=hm$label.example.test; issue $d
DEPLOY_HAPROXY_PEM_PATH=/etc/haproxy/certs DEPLOY_HAPROXY_HOT_UPDATE=yes DEPLOY_HAPROXY_MASTER_CLI=UNIX:/run/haproxy-master.sock \
  acme --deploy -d $d --deploy-hook haproxy
rc=$?; sleep 1; rec haproxy-master $rc "$(same "$(ser $d)" "$(served 127.0.0.1:8443 $d)")"
via() { tail -n 40 "$log" | grep -o -E 'over HAProxy (master CLI|stats socket)' | tail -1 | sed 's/over HAProxy //;s/ /-/'; }
acme --renew -d $d --force
rc=$?; sleep 1; rec haproxy-master-rn $rc "$(same "$(ser $d)" "$(served 127.0.0.1:8443 $d)") via=$(via)"
acme --renew -d $d --force
rc=$?; sleep 1; rec haproxy-master-rn2 $rc "$(same "$(ser $d)" "$(served 127.0.0.1:8443 $d)") via=$(via)"
# the daily cron job once the cert is due (NO_ARI: pebble's ARI window would move the date back out)
sed -i "s/^Le_NextRenewTime=.*/Le_NextRenewTime='1'/" "$(dirof $d)/$d.conf"
NO_ARI=1 acme --cron
rc=$?; sleep 1; rec haproxy-master-cron $rc "$(same "$(ser $d)" "$(served 127.0.0.1:8443 $d)") via=$(via)"
# the same cert moved to the stats socket: later renewals must stay there
DEPLOY_HAPROXY_STATS_SOCKET=UNIX:/run/haproxy/admin.sock acme --deploy -d $d --deploy-hook haproxy
rc=$?; sleep 1; rec haproxy-to-socket $rc "$(same "$(ser $d)" "$(served 127.0.0.1:8443 $d)") via=$(via)"
acme --renew -d $d --force
rc=$?; sleep 1; rec haproxy-socket-rn $rc "$(same "$(ser $d)" "$(served 127.0.0.1:8443 $d)") via=$(via)"

# OpenBao / Vault KV v2 and v1
vget() { curl -sf -H 'X-Vault-Token: root' "http://127.0.0.1:8200/v1/$1" | python3 -c 'import json,sys; j=json.load(sys.stdin)["data"]; j=j.get("data",j); print(j["value"])' 2>/dev/null; }
d=v2$label.example.test; issue $d
VAULT_PREFIX=secret/data/acme VAULT_ADDR=http://127.0.0.1:8200 VAULT_TOKEN=root VAULT_KV_V2=1 acme --deploy -d $d --deploy-hook vault
rc=$?; rec vault-kv2 $rc "cert=$(vget secret/data/acme/$d/cert.pem | diff -q - "$(dirof $d)/$d.cer" >/dev/null && echo same || echo DIFF) key=$(vget secret/data/acme/$d/cert.key | diff -q - "$(dirof $d)/$d.key" >/dev/null && echo same || echo DIFF)"
d=v1$label.example.test; issue $d
VAULT_PREFIX=kv1/acme VAULT_ADDR=http://127.0.0.1:8200 VAULT_TOKEN=root acme --deploy -d $d --deploy-hook vault
rc=$?; rec vault-kv1 $rc "cert=$(vget kv1/acme/$d/cert.pem | diff -q - "$(dirof $d)/$d.cer" >/dev/null && echo same || echo DIFF) fullchain=$(vget kv1/acme/$d/fullchain.pem | diff -q - "$(dirof $d)/fullchain.cer" >/dev/null && echo same || echo DIFF)"

# docker: label lookup, copy into the container, reload; with the docker CLI and over the socket
d=dk.example.test; issue $d
DEPLOY_DOCKER_CONTAINER_LABEL=sh.acme.autoload.domain=dk.example.test DEPLOY_DOCKER_CONTAINER_KEY_FILE=/etc/nginx/ssl/key.pem \
  DEPLOY_DOCKER_CONTAINER_FULLCHAIN_FILE=/etc/nginx/ssl/cert.pem DEPLOY_DOCKER_CONTAINER_RELOAD_CMD="nginx -s reload" \
  acme --deploy -d $d --deploy-hook docker
rc=$?; sleep 2; rec docker-cli $rc "$(same "$(ser $d)" "$(served 127.0.0.1:9443 $d)")"
acme --renew -d $d --force >/dev/null
PATH=/opt/fx/nodocker:$PATH acme --deploy -d $d --deploy-hook docker
rc=$?; sleep 2; rec docker-socket $rc "$(same "$(ser $d)" "$(served 127.0.0.1:9443 $d)")"

# ssh to localhost
d=ss$label.example.test; issue $d; rd=/tmp/sshdeploy-$label; mkdir -p $rd
DEPLOY_SSH_USER=$(id -un) DEPLOY_SSH_SERVER=127.0.0.1 DEPLOY_SSH_CMD="ssh -T -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -i /tmp/deploy_key" \
  DEPLOY_SSH_KEYFILE=$rd/key.pem DEPLOY_SSH_CERTFILE=$rd/cert.pem DEPLOY_SSH_FULLCHAIN=$rd/full.pem DEPLOY_SSH_REMOTE_CMD="touch $rd/reloaded" \
  acme --deploy -d $d --deploy-hook ssh
rc=$?; rec ssh $rc "cert=$(cmp -s $rd/cert.pem "$(dirof $d)/$d.cer" && echo same || echo DIFF) full=$(cmp -s $rd/full.pem "$(dirof $d)/fullchain.cer" && echo same || echo DIFF) cmd=$([ -e $rd/reloaded ] && echo ran || echo NOT)"
acme --renew -d $d --force
rc=$?; rec ssh-renew $rc "cert=$(cmp -s $rd/cert.pem "$(dirof $d)/$d.cer" && echo same || echo DIFF)"
