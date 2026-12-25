#!/bin/bash
# dhcpcd: does "dhcpcd -k <interface>" (or "dhcpcd -x <interface>" with
# "release" in dhcpcd.conf) in manager mode actually stop the interface?
#
#   sudo release.sh <dhcpcd binary> <outdir> <mode>
#     mode ds   dual stack: dnsmasq DHCPv4 + Kea DHCPv6 IA_NA/IA_PD + radvd
#               (RA every 3-10s, M/O flags); dhcpcd -k vc
#     mode v4   IPv4 only: dnsmasq, noipv6; dhcpcd -k vc, then a carrier flap
#     mode v4x  IPv4 only with "release" in dhcpcd.conf; dhcpcd -x vc,
#               then a carrier flap
#     mode r6down  dual stack; the DHCPv6 server goes away, then "dhcpcd -k"
#               (release everything and exit) and 2s later the carrier on
#               vc drops while RELEASE6 is being retransmitted: does the
#               manager still exit?
#     mode kall dual stack, plain "dhcpcd -k" with the servers answering
# The manager also runs on a second uplink (vc2) so it keeps running.
# After the command: hook reasons for vc, addresses, delegated prefixes,
# leases the servers handed out after the command.
set -u
D=$1 OUT=$2 MODE=$3
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)

cleanup() {
	pkill -x dhcpcd 2>/dev/null
	pkill -x kea-dhcp6 2>/dev/null
	pkill -x radvd 2>/dev/null
	pkill -f 'dnsmasq.*--interface=vs' 2>/dev/null
	sleep 1
	ip netns del srv 2>/dev/null
	ip netns del cli 2>/dev/null
	rm -rf /var/lib/dhcpcd-t/* /run/dhcpcd-t/*
}

state() { # state <tag>
	local v4 v42 na pd sl
	v4=$(ip -n cli -4 -o addr show dev vc | awk '{print $4}' | paste -sd, -)
	v42=$(ip -n cli -4 -o addr show dev vc2 | awk '{print $4}' | paste -sd, -)
	na=$(ip -n cli -6 -o addr show dev vc scope global | awk '$4 ~ /\/128$/ {print $4}' | paste -sd, -)
	sl=$(ip -n cli -6 -o addr show dev vc scope global | awk '$4 !~ /\/128$/' | wc -l)
	pd=$(ip -n cli -6 -o addr show dev dn0 scope global | awk '{print $4}' | paste -sd, -)
	printf '%-9s | vc v4=%-15s | vc dhcp6=%-15s | vc slaac=%s | dn0=%-22s | vc2 v4=%s\n' \
		"$1" "${v4:--}" "${na:--}" "$sl" "${pd:--}" "${v42:--}" | tee -a "$OUT/summary.txt"
}

cleanup
ip netns add srv
ip netns add cli
for i in "" 2; do
	ip link add "vs$i" type veth peer name "vc$i"
	ip link set "vs$i" netns srv
	ip link set "vc$i" netns cli
done
ip -n srv link set lo up
ip -n cli link set lo up
ip -n srv addr add 10.50.0.1/24 dev vs
ip -n srv addr add 10.51.0.1/24 dev vs2
ip -n srv addr add fd50::1/64 dev vs nodad
ip -n srv link set vs up
ip -n srv link set vs2 up
ip netns exec srv sysctl -qw net.ipv6.conf.all.forwarding=1
ip -n cli link add dn0 type dummy
ip -n cli link set dn0 up
ip -n cli link set vc up
ip -n cli link set vc2 up
sleep 4

ip netns exec srv dnsmasq --keep-in-foreground --conf-file=/dev/null \
	--port=0 --interface=vs --interface=vs2 --bind-interfaces \
	--dhcp-range=10.50.0.100,10.50.0.150,2m \
	--dhcp-range=10.51.0.100,10.51.0.150,2m \
	--dhcp-leasefile="$OUT/dnsmasq.leases" --log-dhcp \
	--log-facility="$OUT/dnsmasq.log" &

conf=$OUT/dhcpcd.conf
{
	echo "duid"
	echo "persistent"
	echo "vendorclassid"
	echo "option domain_name_servers, domain_name, domain_search"
	echo "require dhcp_server_identifier"
	echo "slaac private"
	echo "noipv4ll"
	echo "allowinterfaces vc vc2 dn0"
	[ "$MODE" = v4x ] && echo "release"
	if [ "$MODE" = ds ] || [ "$MODE" = r6down ] || [ "$MODE" = kall ]; then
		echo "interface vc"
		echo "	ia_na 1"
		echo "	ia_pd 2 dn0/1/64"
		echo "interface vc2"
		echo "	noipv6"
	else
		echo "noipv6"
	fi
	echo "interface dn0"
	echo "	nodhcp"
	echo "	nodhcp6"
	echo "	noipv6rs"
} >"$conf"

if [ "$MODE" = ds ] || [ "$MODE" = r6down ] || [ "$MODE" = kall ]; then
	cat >"$OUT/radvd.conf" <<EOF
interface vs {
	AdvSendAdvert on;
	MinRtrAdvInterval 3;
	MaxRtrAdvInterval 10;
	AdvManagedFlag on;
	AdvOtherConfigFlag on;
	prefix fd50::/64 { AdvOnLink on; AdvAutonomous on; };
};
EOF
	ip netns exec srv radvd -C "$OUT/radvd.conf" -n -p "$OUT/radvd.pid" \
		-m logfile -l "$OUT/radvd.log" &
	mkdir -p /run/kea
	cat >/etc/kea/probe-rel.json <<EOF
{ "Dhcp6": {
  "interfaces-config": { "interfaces": [ "vs" ] },
  "lease-database": { "type": "memfile", "persist": false },
  "server-id": { "type": "LLT", "persist": false },
  "preferred-lifetime": 300, "valid-lifetime": 600,
  "renew-timer": 150, "rebind-timer": 240,
  "subnet6": [ { "id": 1, "subnet": "fd50::/64", "interface": "vs",
    "pools": [ { "pool": "fd50::100-fd50::1ff" } ],
    "pd-pools": [ { "prefix": "fd60::", "prefix-len": 48, "delegated-len": 56 } ] } ],
  "loggers": [ { "name": "kea-dhcp6", "severity": "INFO",
    "output_options": [ { "output": "stdout" } ] } ]
} }
EOF
	KEA_LOCKFILE_DIR=none KEA_PIDFILE_DIR=/run/kea \
		ip netns exec srv kea-dhcp6 -c /etc/kea/probe-rel.json \
		>"$OUT/kea.log" 2>&1 &
	KEA=$!
	sleep 2
fi

hook=$OUT/hook.sh
cat >"$hook" <<EOF
#!/bin/sh
echo "\$(date +%s) \$interface \$reason" >>"$OUT/hook.log"
EOF
chmod 755 "$hook"

ip netns exec cli "$D" -f "$conf" -c "$hook" -B -d -j "$OUT/dhcpcd.log" \
	>"$OUT/dhcpcd.stderr" 2>&1 &
MGR=$!
echo "$("$D" --version | head -1), mode $MODE" | tee -a "$OUT/summary.txt"
sleep 25
state bound

if [ "$MODE" = r6down ] || [ "$MODE" = kall ]; then
	if [ "$MODE" = r6down ]; then
		kill "$KEA"
		sleep 1
	fi
	T0=$(date +%s)
	timeout 90 ip netns exec cli "$D" -f "$conf" -k >"$OUT/ctl.log" 2>&1 &
	CTL=$!
	sleep 2
	if [ "$MODE" = r6down ]; then
		ip -n srv link set vs down
		echo "carrier on vc dropped 2s after dhcpcd -k" | tee -a "$OUT/summary.txt"
	fi
	for i in $(seq 1 60); do kill -0 "$MGR" 2>/dev/null || break; sleep 1; done
	if kill -0 "$MGR" 2>/dev/null; then
		echo "manager STILL RUNNING 60s after dhcpcd -k" | tee -a "$OUT/summary.txt"
		ip -n srv link set vs up
		sleep 15
		kill -0 "$MGR" 2>/dev/null && echo "... and still running 15s after the carrier came back" | tee -a "$OUT/summary.txt"
		grep -E 'RELEASE6|carrier|vc:' "$OUT/dhcpcd.log" | tail -8 | sed 's/^/LOG: /' | tee -a "$OUT/summary.txt"
		kill -KILL "$MGR"
	else
		echo "manager exited $(( $(date +%s) - T0 ))s after dhcpcd -k" | tee -a "$OUT/summary.txt"
	fi
	echo "hook reasons after dhcpcd -k: $(awk -v t="$T0" '$1 >= t {print $2 ":" $3}' "$OUT/hook.log" | paste -sd' ' -)" | tee -a "$OUT/summary.txt"
	[ "$MODE" = kall ] && echo "Kea: $(grep -c DHCP6_RELEASE_ "$OUT/kea.log") RELEASE log lines" | tee -a "$OUT/summary.txt"
	echo "addresses left on vc / dn0: $(ip -n cli -o addr show scope global | awk '$2 == "vc" || $2 == "dn0" {print $2 "=" $4}' | paste -sd' ' -)" | tee -a "$OUT/summary.txt"
	wait "$CTL"; echo "dhcpcd -k client: exit $? ($(tail -1 "$OUT/ctl.log"))" | tee -a "$OUT/summary.txt"
	wait "$MGR"; echo "manager exit status: $?" | tee -a "$OUT/summary.txt"
	cleanup
	chmod -R a+rX "$OUT"
	exit 0
fi

T0=$(date +%s)
case "$MODE" in
v4x) CMD=-x ;;
*) CMD=-k ;;
esac
timeout 30 ip netns exec cli "$D" -f "$conf" "$CMD" vc >"$OUT/ctl.log" 2>&1
echo "dhcpcd $CMD vc: exit $?" | tee -a "$OUT/summary.txt"
sleep 20
state "after$CMD"
echo "vc hook reasons after dhcpcd $CMD vc: $(awk -v t="$T0" '$1 >= t && $2 == "vc" {print $3}' "$OUT/hook.log" | paste -sd' ' -)" |
	tee -a "$OUT/summary.txt"
if [ "$MODE" = ds ]; then
	echo "Kea leases handed out after dhcpcd $CMD vc: $(awk -v t="$(date -d @"$T0" '+%H:%M:%S')" '$2 >= t && /DHCP6_(PD_)?LEASE_ALLOC/' "$OUT/kea.log" | grep -oE '(address|prefix) [0-9a-f:]+(/[0-9]+)?' | paste -sd, -)" |
		tee -a "$OUT/summary.txt"
fi

ip -n srv link set vs down
sleep 3
ip -n srv link set vs up
sleep 20
state carrier
echo "vc hook reasons after the carrier flap: $(awk -v t="$((T0 + 21))" '$1 >= t && $2 == "vc" {print $3}' "$OUT/hook.log" | paste -sd' ' -)" |
	tee -a "$OUT/summary.txt"
echo "dnsmasq ACKs on vs after dhcpcd $CMD vc: $(awk -v t="$(date -d @"$T0" '+%H:%M:%S')" '$3 >= t && /DHCPACK\(vs\)/' "$OUT/dnsmasq.log" | grep -oE '10\.50\.0\.[0-9]+' | paste -sd, -)" |
	tee -a "$OUT/summary.txt"

# the interface must still be startable again by hand
T1=$(date +%s)
timeout 30 ip netns exec cli "$D" -f "$conf" vc >>"$OUT/ctl.log" 2>&1
echo "dhcpcd vc (start it again): exit $?" | tee -a "$OUT/summary.txt"
sleep 15
state restart
echo "vc hook reasons after dhcpcd vc: $(awk -v t="$T1" '$1 >= t && $2 == "vc" {print $3}' "$OUT/hook.log" | paste -sd' ' -)" |
	tee -a "$OUT/summary.txt"

timeout 30 ip netns exec cli "$D" -f "$conf" -x >>"$OUT/ctl.log" 2>&1
for i in $(seq 1 20); do kill -0 "$MGR" 2>/dev/null || break; sleep 1; done
kill -0 "$MGR" 2>/dev/null && { echo "manager did not exit" | tee -a "$OUT/summary.txt"; kill -KILL "$MGR"; }
wait "$MGR"
echo "manager exit status: $?" | tee -a "$OUT/summary.txt"
grep -hE 'Sanitizer|segfault|exited unexpectedly' "$OUT"/dhcpcd.log "$OUT"/dhcpcd.stderr | head -10 | sed 's/^/LOGHIT: /' | tee -a "$OUT/summary.txt"
cleanup
chmod -R a+rX "$OUT"
