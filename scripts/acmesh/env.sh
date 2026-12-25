#!/bin/bash
# env.sh deps|pebble|src <repo> <ref> <dir>
# deps: tools for the fetcher / shell matrix
# pebble: start pebble (strict) + pebble-challtestsrv (DNS on :8053 only) on this runner
# src: check out an acme.sh ref and drop the challtestsrv dns hook into it
set -eu
PEBBLE_VER=${PEBBLE_VER:-v2.10.3}
case "$1" in
deps)
  sudo apt-get update -qq
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq socat dash busybox wget wget2 mksh >/dev/null 2>&1 || \
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq socat dash busybox wget mksh >/dev/null
  # PATH overlays that make "wget" one of the three implementations
  sudo mkdir -p /opt/fx/wget /opt/fx/wget2 /opt/fx/bbwget
  sudo ln -sf "$(command -v wget)" /opt/fx/wget/wget
  if command -v wget2 >/dev/null; then sudo ln -sf "$(command -v wget2)" /opt/fx/wget2/wget; fi
  sudo ln -sf "$(command -v busybox)" /opt/fx/bbwget/wget
  echo "kernel: $(uname -r) arch: $(uname -m) os: $(. /etc/os-release; echo $PRETTY_NAME)"
  for t in bash dash mksh curl openssl socat; do printf '%s: ' "$t"; dpkg-query -W -f '${Version}\n' "$t" 2>/dev/null || echo "?"; done
  printf 'busybox: '; busybox 2>&1 | head -1
  printf 'wget: '; wget --version | head -1
  printf 'wget2: '; (wget2 --version 2>/dev/null | head -1) || echo none
  ;;
pebble)
  arch=amd64; [ "$(uname -m)" = aarch64 ] && arch=arm64
  d=/opt/pebble; sudo mkdir -p $d; sudo chown "$(id -u)" $d; cd $d
  for b in pebble pebble-challtestsrv; do
    curl -fsSL "https://github.com/letsencrypt/pebble/releases/download/$PEBBLE_VER/$b-linux-$arch.tar.gz" | tar xz
    f=$(find . -type f -name "$b" | head -1); mv "$f" "./$b.bin"; chmod +x "./$b.bin"
  done
  git clone -q --depth 1 -b "$PEBBLE_VER" https://github.com/letsencrypt/pebble.git src
  cd src
  nohup ../pebble-challtestsrv.bin -http01 "" -https01 "" -tlsalpn01 "" -doh "" -dnsserver :8053 \
    -management :8055 -defaultIPv4 127.0.0.1 -defaultIPv6 "" >../challtestsrv.log 2>&1 &
  PEBBLE_VA_NOSLEEP=1 PEBBLE_WFE_NONCEREJECT=0 PEBBLE_AUTHZREUSE=0 PEBBLE_ALTERNATE_ROOTS=1 \
    nohup ../pebble.bin -config test/config/pebble-config.json -dnsserver 127.0.0.1:8053 -strict \
    >../pebble.log 2>&1 &
  for i in $(seq 60); do
    curl -ksf https://localhost:14000/dir >/dev/null && curl -sf http://127.0.0.1:8055/ -o /dev/null -w '' 2>/dev/null; \
    curl -ksf https://localhost:14000/dir >/dev/null && break; sleep 1
  done
  curl -ksf https://localhost:14000/dir
  echo
  for r in 0 1; do
    curl -ksf "https://localhost:15000/roots/$r" >"$d/root$r.pem"
    echo "root$r: $(openssl x509 -noout -subject -in "$d/root$r.pem")"
  done
  ;;
src)
  repo=$2 ref=$3 dir=$4
  git clone -q "https://github.com/$repo.git" "$dir"
  git -C "$dir" checkout -q "$ref"
  echo "$ref = $(git -C "$dir" rev-parse HEAD) ($(git -C "$dir" log -1 --format=%s | cut -c1-60))"
  cp "$(dirname "$0")/dns_ctst.sh" "$dir/dnsapi/dns_ctst.sh"
  ;;
esac
