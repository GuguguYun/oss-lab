#!/bin/bash
# dhcpcd interop probe: real servers (dnsmasq DHCPv4, Kea DHCPv6 IA_NA + IA_PD,
# radvd RA) in network namespaces, one dhcpcd build per run.
#
#   probe.sh deps
#   probe.sh build <repo> <ref> <name> [configure args...]   -> /opt/<name>
#   sudo probe.sh scen <name> <outdir>
#
# Scenario (one dhcpcd manager, privsep on):
#   bound -> renewed (v6 T1 20s, v4 T1 60s) -> MAC change on the upstream
#   interface -> server-side renumbering (Kea restarted with new NA/PD pools)
#   -> carrier flap -> dhcpcd -k vc (release) -> dhcpcd -x (exit)
# After every step: addresses, routes, delegated prefixes on dn0, live
# processes.  Hook script dumps reason + new_/old_ variables.
set -u

deps() {
	echo 'exit 101' | sudo tee /usr/sbin/policy-rc.d >/dev/null
	sudo chmod +x /usr/sbin/policy-rc.d
	sudo apt-get update -qq
	sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
		dnsmasq-base kea-dhcp6-server radvd libudev-dev tcpdump \
		>/dev/null
	sudo rm -f /usr/sbin/policy-rc.d
	# Ubuntu 24.04's AppArmor profile for kea-dhcp6 refuses our PID file
	if [ -e /etc/apparmor.d/usr.sbin.kea-dhcp6 ]; then
		sudo apparmor_parser -R /etc/apparmor.d/usr.sbin.kea-dhcp6 2>/dev/null
		sudo ln -sf /etc/apparmor.d/usr.sbin.kea-dhcp6 /etc/apparmor.d/disable/
	fi
	id dhcpcdt >/dev/null 2>&1 ||
		sudo useradd --system --home-dir /var/lib/dhcpcd-t \
			--shell /usr/sbin/nologin dhcpcdt
	sudo mkdir -p /var/lib/dhcpcd-t /run/dhcpcd-t
	echo "kea: $(kea-dhcp6 -v 2>&1 | head -1)  dnsmasq: $(dnsmasq -v | head -1)"
	echo "radvd: $(radvd -v 2>&1 | head -1)"
}

build() {
	local repo=$1 ref=$2 name=$3
	shift 3
	rm -rf "src-$name"
	git clone -q --filter=blob:none "https://github.com/$repo" "src-$name"
	git -C "src-$name" checkout -q "$ref"
	echo "$name: $repo $ref $(git -C "src-$name" rev-parse HEAD) ($(git -C "src-$name" describe --tags --always))"
	(
		cd "src-$name" &&
		./configure --prefix="/opt/$name" --sbindir="/opt/$name/sbin" \
			--libexecdir="/opt/$name/libexec" \
			--sysconfdir="/opt/$name/etc" --mandir="/opt/$name/man" \
			--dbdir=/var/lib/dhcpcd-t --rundir=/run/dhcpcd-t \
			--privsepuser=dhcpcdt "$@" >configure.log 2>&1 &&
		make -j"$(nproc)" >make.log 2>&1 &&
		sudo make install >install.log 2>&1
	) || { echo "BUILD FAILED"; tail -40 "src-$name"/*.log; return 1; }
	echo "configure: $*"
	"/opt/$name/sbin/dhcpcd" --version | head -1
}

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

kea_conf() { # kea_conf <na pool> <pd prefix> <file>
	cat >"$3" <<EOF
{ "Dhcp6": {
  "interfaces-config": { "interfaces": [ "vs" ] },
  "lease-database": { "type": "memfile", "persist": false },
  "server-id": { "type": "LLT", "persist": false },
  "preferred-lifetime": 40, "valid-lifetime": 80,
  "renew-timer": 20, "rebind-timer": 32,
  "subnet6": [ { "id": 1, "subnet": "fd50::/64", "interface": "vs",
    "pools": [ { "pool": "$1" } ],
    "pd-pools": [ { "prefix": "$2", "prefix-len": 48, "delegated-len": 56 } ] } ],
  "option-data": [ { "name": "dns-servers", "data": "fd50::1" } ],
  "loggers": [ { "name": "kea-dhcp6", "severity": "INFO",
    "output_options": [ { "output": "stdout" } ] } ]
} }
EOF
}

kea_start() { # kea_start <tag>
	# Ubuntu's AppArmor profile for kea-dhcp6 only allows /etc/kea and
	# /run/kea, so the config and PID file live there.
	mkdir -p /run/kea
	cp "$OUT/kea-$1.json" "/etc/kea/probe-$1.json"
	KEA_LOCKFILE_DIR=none KEA_PIDFILE_DIR=/run/kea \
		ip netns exec srv kea-dhcp6 -c "/etc/kea/probe-$1.json" \
		>>"$OUT/kea.log" 2>&1 &
	KEA=$!
	sleep 2
	kill -0 "$KEA" 2>/dev/null || echo "KEA $1 FAILED: $(tail -2 "$OUT/kea.log")" | tee -a "$OUT/summary.txt"
}

snap() { # snap <tag>
	local t=$1 v4 na sl pd d4 d6 np
	v4=$(ip -n cli -4 -o addr show dev vc 2>/dev/null | awk '{print $4}' | sort | paste -sd, -)
	na=$(ip -n cli -6 -o addr show dev vc scope global 2>/dev/null | awk '$4 ~ /^fd50::1[0-9a-f][0-9a-f]\// || $4 ~ /^fd50::2[0-9a-f][0-9a-f]\// {print $4}' | sort | paste -sd, -)
	sl=$(ip -n cli -6 -o addr show dev vc scope global 2>/dev/null | awk '$4 !~ /^fd50::[12][0-9a-f][0-9a-f]\// {print $4}' | wc -l)
	pd=$(ip -n cli -6 -o addr show dev dn0 scope global 2>/dev/null | awk '{print $4}' | sort | paste -sd, -)
	d4=$(ip -n cli -4 route show default 2>/dev/null | awk '{print $3}' | paste -sd, -)
	d6=$(ip -n cli -6 route show default 2>/dev/null | wc -l)
	np=$(pgrep -x dhcpcd | wc -l)
	printf '%-10s | v4=%-16s | na=%-22s | slaac=%s | dn0=%-28s | def4=%-9s | def6=%s | procs=%s\n' \
		"$t" "${v4:--}" "${na:--}" "$sl" "${pd:--}" "${d4:--}" "$d6" "$np" | tee -a "$OUT/summary.txt"
	{
		echo "===== $t $(date +%T)"
		ip -n cli -br link
		ip -n cli addr
		ip -n cli -4 route
		ip -n cli -6 route
		pgrep -ax dhcpcd
	} >>"$OUT/snap.txt" 2>&1
}

stop_mgr() { # stop_mgr <pid> <dhcpcd> <conf>
	local mgr=$1 i rc
	timeout 30 ip netns exec cli "$2" -f "$3" -x >>"$OUT/ctl.log" 2>&1
	echo "dhcpcd -x: $?" | tee -a "$OUT/summary.txt"
	for i in $(seq 1 20); do
		kill -0 "$mgr" 2>/dev/null || break
		sleep 1
	done
	if kill -0 "$mgr" 2>/dev/null; then
		echo "manager still running 20s after -x" | tee -a "$OUT/summary.txt"
		pgrep -ax dhcpcd | tee -a "$OUT/summary.txt"
		top -b -n1 | grep dhcpcd | head -5 | tee -a "$OUT/summary.txt"
		kill -TERM "$mgr"; sleep 3; kill -KILL "$mgr" 2>/dev/null
	fi
	wait "$mgr"; rc=$?
	echo "manager exit status: $rc" | tee -a "$OUT/summary.txt"
}

scen() {
	NAME=$1 OUT=$2
	local D=/opt/$NAME/sbin/dhcpcd conf hook rc
	mkdir -p "$OUT"
	OUT=$(cd "$OUT" && pwd)
	cleanup
	ip netns add srv
	ip netns add cli
	ip link add vs type veth peer name vc
	ip link set vs netns srv
	ip link set vc netns cli
	ip -n srv link set lo up
	ip -n cli link set lo up
	ip -n srv link set vs address 02:00:00:00:50:01
	ip -n cli link set vc address 02:00:00:00:50:02
	ip -n srv addr add 10.50.0.1/24 dev vs
	ip -n srv addr add fd50::1/64 dev vs nodad
	ip -n srv link set vs up
	ip netns exec srv sysctl -qw net.ipv6.conf.all.forwarding=1
	ip -n cli link add dn0 type dummy
	ip -n cli link set dn0 up
	# carrier on both ends so vs has a link-local address before Kea and
	# radvd open their sockets
	ip -n cli link set vc up
	sleep 4

	ip netns exec srv dnsmasq --keep-in-foreground --conf-file=/dev/null \
		--port=0 --interface=vs --bind-interfaces \
		--dhcp-range=10.50.0.100,10.50.0.150,2m \
		--dhcp-option=option:router,10.50.0.1 \
		--dhcp-option=option:dns-server,10.50.0.1 \
		--dhcp-leasefile="$OUT/dnsmasq.leases" \
		--pid-file="$OUT/dnsmasq.pid" --log-dhcp \
		--log-facility="$OUT/dnsmasq.log" &
	cat >"$OUT/radvd.conf" <<EOF
interface vs {
	AdvSendAdvert on;
	MinRtrAdvInterval 3;
	MaxRtrAdvInterval 10;
	AdvManagedFlag on;
	AdvOtherConfigFlag on;
	prefix fd50::/64 { AdvOnLink on; AdvAutonomous on;
		AdvPreferredLifetime 120; AdvValidLifetime 300; };
	RDNSS fd50::1 { };
	DNSSL example.test { };
};
EOF
	ip netns exec srv radvd -C "$OUT/radvd.conf" -n -p "$OUT/radvd.pid" \
		-m logfile -l "$OUT/radvd.log" &
	kea_conf fd50::100-fd50::1ff fd60:: "$OUT/kea-1.json"
	kea_conf fd50::200-fd50::2ff fd61:: "$OUT/kea-2.json"
	kea_start 1
	sleep 2

	conf=$OUT/dhcpcd.conf
	cat >"$conf" <<EOF
duid
persistent
vendorclassid
option domain_name_servers, domain_name, domain_search
option classless_static_routes
option interface_mtu
require dhcp_server_identifier
slaac private
noipv4ll
allowinterfaces vc dn0
interface vc
	ia_na 1
	ia_pd 2 dn0/1/64
interface dn0
	nodhcp
	nodhcp6
	noipv6rs
EOF
	hook=$OUT/hook.sh
	cat >"$hook" <<EOF
#!/bin/sh
{ echo "--- \$(date +%T) reason=\$reason if=\$interface pid=\$pid"
  env | grep -E '^(new|old)_' | grep -E 'ip_address|subnet|routers|ia_na|ia_pd|prefix|lease_time|dhcp6_server_id|nd[0-9]*_prefix' | sort
} >>"$OUT/hook.log" 2>&1
EOF
	chmod 755 "$hook"

	export ASAN_OPTIONS="detect_leaks=0:abort_on_error=0"
	ip netns exec cli "$D" -f "$conf" -c "$hook" -B -d -j "$OUT/dhcpcd.log" \
		>"$OUT/dhcpcd.stderr" 2>&1 &
	local MGR=$!
	echo "dhcpcd manager pid $MGR ($("$D" --version | head -1))"

	sleep 25; snap bound
	sleep 30; snap renewed
	# somebody else removes the delegated address from dn0
	local pd1
	pd1=$(ip -n cli -6 -o addr show dev dn0 scope global | awk '{print $4; exit}')
	if [ -n "$pd1" ]; then
		ip -n cli addr del "$pd1" dev dn0
		echo "deleted $pd1 from dn0" | tee -a "$OUT/summary.txt"
	fi
	sleep 8; snap extdel
	sleep 25; snap extdelrn
	ip -n cli link set vc address 02:00:00:00:50:03
	sleep 15; snap mac
	kill "$KEA"; wait "$KEA" 2>/dev/null
	kea_start 2
	sleep 45; snap renumber
	ip -n srv link set vs down
	sleep 6; snap carrierdn
	ip -n srv link set vs up
	sleep 25; snap carrierup
	timeout 30 ip netns exec cli "$D" -f "$conf" -k vc >>"$OUT/ctl.log" 2>&1
	echo "dhcpcd -k vc: $?" | tee -a "$OUT/summary.txt"
	sleep 6; snap release
	stop_mgr "$MGR" "$D" "$conf"
	# second start: persistent lease files on disk
	ip netns exec cli "$D" -f "$conf" -c "$hook" -B -d -j "$OUT/dhcpcd2.log" \
		>"$OUT/dhcpcd2.stderr" 2>&1 &
	MGR=$!
	sleep 25; snap restart
	timeout 30 ip netns exec cli "$D" -f "$conf" -n vc >>"$OUT/ctl.log" 2>&1
	echo "dhcpcd -n vc: $?" | tee -a "$OUT/summary.txt"
	sleep 15; snap rebind
	stop_mgr "$MGR" "$D" "$conf"
	snap exited
	grep -E 'SIGSYS|Bad system call|segfault|Sanitizer|ERROR|assert|abort|exited unexpectedly' \
		"$OUT"/dhcpcd*.log "$OUT"/dhcpcd*.stderr 2>/dev/null | grep -v "sandbox: seccomp" | head -20 |
		sed 's/^/LOGHIT: /' | tee -a "$OUT/summary.txt"
	ls "$OUT"/asan* >/dev/null 2>&1 &&
		{ echo "ASAN REPORTS:"; head -60 "$OUT"/asan*; } | tee -a "$OUT/summary.txt"
	dmesg 2>/dev/null | grep -iE 'dhcpcd|audit.*sig=31' | tail -5 | sed 's/^/DMESG: /' | tee -a "$OUT/summary.txt"
	cleanup
	chmod -R a+rX "$OUT"
}

cmd=$1
shift
"$cmd" "$@"
