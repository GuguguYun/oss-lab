#!/bin/bash
# dnssrv.sh <bind|knot|pdns|nsd|technitium>
# Starts that DNS server on 127.0.0.1:53, authoritative for example.test
# (apex and * pointing at 127.0.0.1), and writes the acme.sh dns plugin
# settings to /opt/dnsenv.sh.
set -eu
kind=$1
# systemd-resolved stays: it listens on 127.0.0.53/54, not 127.0.0.1
ZONE='$TTL 60
@ IN SOA ns1.example.test. hostmaster.example.test. 1 3600 600 86400 60
@ IN NS ns1.example.test.
ns1 IN A 127.0.0.1
@ IN A 127.0.0.1
* IN A 127.0.0.1
'
SECRET=$(openssl rand -base64 32)
apt_i() { sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@" >/dev/null; }
sudo apt-get update -qq
apt_i bind9-dnsutils
case $kind in
bind)
  apt_i bind9
  sudo systemctl stop named || true
  printf 'key "acme" {\n  algorithm hmac-sha256;\n  secret "%s";\n};\n' "$SECRET" | sudo tee /etc/bind/acme.key >/dev/null
  sudo cp /etc/bind/acme.key /opt/acme.key; sudo chmod 644 /opt/acme.key
  sudo tee /etc/bind/acme.conf >/dev/null <<CONF
include "/etc/bind/acme.key";
options { directory "/var/cache/bind"; listen-on port 53 { 127.0.0.1; }; listen-on-v6 { none; };
  recursion no; allow-query { any; }; };
zone "example.test" { type primary; file "/var/lib/bind/example.test.db"; update-policy { grant acme zonesub ANY; }; };
CONF
  echo "$ZONE" | sudo tee /var/lib/bind/example.test.db >/dev/null
  sudo chown bind:bind /var/lib/bind/example.test.db
  sudo named -u bind -c /etc/bind/acme.conf
  echo "export NSUPDATE_SERVER=127.0.0.1 NSUPDATE_KEY=/opt/acme.key PLUGIN=dns_nsupdate" >/opt/dnsenv.sh
  ;;
knot)
  apt_i knot knot-dnsutils
  sudo systemctl stop knot || true
  sudo tee /etc/knot/acme.conf >/dev/null <<CONF
server:
    listen: 127.0.0.1@53
    rundir: /run/knot
    user: knot:knot
key:
  - id: acme
    algorithm: hmac-sha256
    secret: $SECRET
acl:
  - id: upd
    key: acme
    action: update
zone:
  - domain: example.test
    storage: /var/lib/knot
    file: example.test.zone
    acl: upd
CONF
  echo "$ZONE" | sudo tee /var/lib/knot/example.test.zone >/dev/null
  sudo chown knot:knot /var/lib/knot/example.test.zone
  sudo mkdir -p /run/knot; sudo chown knot:knot /run/knot
  sudo knotd -d -c /etc/knot/acme.conf
  echo "export KNOT_SERVER=127.0.0.1 KNOT_KEY='hmac-sha256:acme $SECRET' PLUGIN=dns_knot" >/opt/dnsenv.sh
  ;;
pdns)
  apt_i pdns-server pdns-backend-sqlite3 sqlite3
  sudo systemctl stop pdns || true
  sudo mkdir -p /etc/powerdns/acme /var/lib/powerdns
  sudo rm -f /var/lib/powerdns/acme.sqlite3
  sudo sqlite3 /var/lib/powerdns/acme.sqlite3 </usr/share/doc/pdns-backend-sqlite3/schema.sqlite3.sql
  sudo chown -R pdns:pdns /var/lib/powerdns
  sudo tee /etc/powerdns/acme/pdns.conf >/dev/null <<CONF
launch=gsqlite3
gsqlite3-database=/var/lib/powerdns/acme.sqlite3
local-address=127.0.0.1
local-port=53
api=yes
api-key=acmesecret
webserver=yes
webserver-address=127.0.0.1
webserver-port=8081
webserver-allow-from=127.0.0.0/8
CONF
  echo "$ZONE" >/tmp/example.test.zone
  sudo pdnsutil --config-dir=/etc/powerdns/acme load-zone example.test /tmp/example.test.zone
  sudo -u pdns true 2>/dev/null; sudo chown -R pdns:pdns /var/lib/powerdns
  sudo sh -c 'nohup pdns_server --config-dir=/etc/powerdns/acme --daemon=no --guardian=no --setuid=pdns --setgid=pdns >/opt/pdns.log 2>&1 &'
  for i in $(seq 30); do curl -sf -H 'X-API-Key: acmesecret' http://127.0.0.1:8081/api/v1/servers/localhost/zones >/dev/null && break; sleep 1; done
  echo "export PDNS_Url=http://127.0.0.1:8081 PDNS_ServerId=localhost PDNS_Token=acmesecret PLUGIN=dns_pdns" >/opt/dnsenv.sh
  ;;
nsd)
  apt_i nsd
  sudo systemctl stop nsd || true
  sudo nsd-control-setup >/dev/null 2>&1 || true
  sudo tee /etc/nsd/nsd.conf >/dev/null <<CONF
server:
    ip-address: 127.0.0.1
    port: 53
    zonesdir: /etc/nsd
remote-control:
    control-enable: yes
zone:
    name: example.test
    zonefile: example.test.zone
CONF
  echo "$ZONE" | sudo tee /etc/nsd/example.test.zone >/dev/null
  sudo chmod 666 /etc/nsd/example.test.zone; sudo chmod 777 /etc/nsd
  sudo systemctl start nsd
  echo "export Nsd_ZoneFile=/etc/nsd/example.test.zone Nsd_Command='sudo nsd-control reload example.test' PLUGIN=dns_nsd" >/opt/dnsenv.sh
  ;;
technitium)
  docker run -d --name tdns -e DNS_SERVER_ADMIN_PASSWORD=acmeadmin -e DNS_SERVER_RECURSION=Deny \
    -p 127.0.0.1:53:53/udp -p 127.0.0.1:53:53/tcp -p 127.0.0.1:5380:5380 technitium/dns-server:latest >/dev/null
  tok=
  for i in $(seq 60); do
    tok=$(curl -sf "http://127.0.0.1:5380/api/user/login?user=admin&pass=acmeadmin" | sed -n 's/.*"token":"\([^"]*\)".*/\1/p') && [ -n "$tok" ] && break; sleep 2
  done
  curl -sf "http://127.0.0.1:5380/api/zones/create?token=$tok&zone=example.test&type=Primary" >/dev/null
  for n in example.test '*.example.test' ns1.example.test; do
    curl -sf "http://127.0.0.1:5380/api/zones/records/add?token=$tok&domain=$n&type=A&ipAddress=127.0.0.1&overwrite=true" >/dev/null
  done
  echo "export Technitium_Server=http://127.0.0.1:5380 Technitium_Token=$tok PLUGIN=dns_technitium" >/opt/dnsenv.sh
  ;;
esac
sleep 2
echo "$kind: $(dig +short @127.0.0.1 x.example.test A) soa=$(dig +short @127.0.0.1 example.test SOA | cut -d' ' -f1-3)"
