#!/bin/bash
# deployenv.sh: targets for acme.sh deploy hooks on this runner
#  haproxy (master-worker, stats socket + master CLI, crt directory) on 127.0.0.1:8443
#  OpenBao dev server (KV v2 at secret/, KV v1 at kv1/) on 127.0.0.1:8200
#  nginx container labelled sh.acme.autoload.domain=dk.example.test on 127.0.0.1:9443
#  sshd on 127.0.0.1:22 with a key for the runner user
set -eu
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq haproxy socat openssh-server >/dev/null
sudo systemctl stop haproxy || true
selfsigned() { openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 3 -subj "/CN=$1" -keyout "$2.key" -out "$2.crt" 2>/dev/null; }
sudo mkdir -p /etc/haproxy/certs /run/haproxy; sudo chmod 777 /etc/haproxy/certs
selfsigned default /tmp/hpdef; cat /tmp/hpdef.crt /tmp/hpdef.key >/etc/haproxy/certs/default.pem
sudo tee /etc/haproxy/acme.cfg >/dev/null <<'CFG'
global
  stats socket /run/haproxy/admin.sock mode 666 level admin
defaults
  mode http
  timeout connect 5s
  timeout client 30s
  timeout server 30s
frontend fe
  bind 127.0.0.1:8443 ssl crt /etc/haproxy/certs/
  http-request return status 200 content-type text/plain string ok
CFG
sudo haproxy -W -D -S /run/haproxy-master.sock,mode,666 -f /etc/haproxy/acme.cfg -p /run/haproxy.pid
echo "haproxy: $(haproxy -v | head -1)"
docker run -d --name bao -p 127.0.0.1:8200:8200 -e BAO_DEV_ROOT_TOKEN_ID=root -e BAO_DEV_LISTEN_ADDRESS=0.0.0.0:8200 \
  quay.io/openbao/openbao:latest server -dev >/dev/null
for i in $(seq 60); do curl -sf http://127.0.0.1:8200/v1/sys/health >/dev/null && break; sleep 1; done
curl -sf -H 'X-Vault-Token: root' -X POST -d '{"type":"kv","options":{"version":"1"}}' http://127.0.0.1:8200/v1/sys/mounts/kv1
echo "openbao: $(curl -sf http://127.0.0.1:8200/v1/sys/health | sed -n 's/.*"version":"\([^"]*\)".*/\1/p')"
selfsigned dkdefault /tmp/dk
cat >/tmp/dk.conf <<'NG'
server { listen 443 ssl; ssl_certificate /etc/nginx/ssl/cert.pem; ssl_certificate_key /etc/nginx/ssl/key.pem; return 200 ok; }
NG
docker create --name dk --label sh.acme.autoload.domain=dk.example.test -p 127.0.0.1:9443:443 nginx:stable >/dev/null
docker cp /tmp/dk.conf dk:/etc/nginx/conf.d/dk.conf
mkdir -p /tmp/dkssl && cp /tmp/dk.crt /tmp/dkssl/cert.pem && cp /tmp/dk.key /tmp/dkssl/key.pem && docker cp /tmp/dkssl dk:/etc/nginx/ssl
docker start dk >/dev/null; sleep 2
echo "nginx container: $(docker exec dk nginx -v 2>&1)"
sudo systemctl start ssh || sudo systemctl start sshd
mkdir -p ~/.ssh && ssh-keygen -q -t ed25519 -N '' -f /tmp/deploy_key && cat /tmp/deploy_key.pub >>~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys
ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -i /tmp/deploy_key -T 127.0.0.1 true && echo "sshd: ok"
mkdir -p /opt/fx/nodocker && printf '#!/bin/sh\nexit 1\n' >/opt/fx/nodocker/docker && chmod +x /opt/fx/nodocker/docker
echo "master CLI 'show ssl cert':    $(echo 'show ssl cert' | socat UNIX:/run/haproxy-master.sock - | head -3 | tr '\n' '|')"
echo "master CLI '@1 show ssl cert': $(echo '@1 show ssl cert' | socat UNIX:/run/haproxy-master.sock - | head -3 | tr '\n' '|')"
echo "master CLI 'show ssl crt-list': $(echo 'show ssl crt-list' | socat UNIX:/run/haproxy-master.sock - | head -3 | tr '\n' '|')"
