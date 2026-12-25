#!/usr/bin/env sh
# test-only dns hook: puts the TXT record into pebble-challtestsrv's DNS server
dns_ctst_add() {
  curl -sS -X POST -d "{\"host\":\"$1.\",\"value\":\"$2\"}" http://127.0.0.1:8055/set-txt
}
dns_ctst_rm() {
  curl -sS -X POST -d "{\"host\":\"$1.\"}" http://127.0.0.1:8055/clear-txt
}
