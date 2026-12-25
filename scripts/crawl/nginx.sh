#!/bin/bash
# start an unprivileged nginx on :8080 serving $1, logging "$connection $connection_requests $uri" to /tmp/ng/access.log
set -e
root=$1
mkdir -p /tmp/ng/logs
cat > /tmp/ng/nginx.conf <<CONF
worker_processes 2;
pid /tmp/ng/nginx.pid;
error_log /tmp/ng/error.log;
events { worker_connections 4096; }
http {
  access_log off;
  log_format bench '\$connection \$connection_requests \$request_uri \$status';
  keepalive_requests 100000;
  keepalive_timeout 60s;
  client_body_temp_path /tmp/ng/cb; proxy_temp_path /tmp/ng/px; fastcgi_temp_path /tmp/ng/fc; uwsgi_temp_path /tmp/ng/uw; scgi_temp_path /tmp/ng/sc;
  types { text/html html; text/css css; }
  server {
    listen 127.0.0.1:8080;
    access_log /tmp/ng/access.log bench;
    root $root;
    location = /s.css { return 200 "body{}"; }
  }
}
CONF
nginx -c /tmp/ng/nginx.conf -p /tmp/ng
sleep 1
curl -sf -o /dev/null http://127.0.0.1:8080/p/0.html && echo "nginx up"
