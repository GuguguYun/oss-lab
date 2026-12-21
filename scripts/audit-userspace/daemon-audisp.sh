#!/bin/bash
# daemon-audisp.sh <test> <sizes...> - audisp plugins under load (run as root)
#
# tests:
#   audisp-afunix P...  af_unix plugin, P storm processes for DUR s, one client
#                       (env: CLIENT=reader|slow|none|reconnect, INFMT=binary|string
#                        plugin input format, OUTFMT=string|binary, QD plugin queue depth)
#   audisp-afkill       SIGKILL the af_unix plugin, see whether it comes back
#   audisp-syslog P...  syslog plugin under the same load
# Prints markdown table rows on stdout.
set -u
S=$(cd "$(dirname "$0")" && pwd)
. "$S/daemon-lib.sh"

test=$1
shift
DUR=${DUR:-20}
SUID=""

setup_storm() {
	id stormer > /dev/null 2>&1 || useradd -M -s /usr/sbin/nologin stormer
	SUID=$(id -u stormer)
	mkdir -p /tmp/storm && : > /tmp/storm/f && chmod 755 /tmp/storm && chmod 644 /tmp/storm/f
}

# storm <np> <secs> <tag>: run storm processes in the background, sets STORM_PIDS
storm() {
	local i
	STORM_PIDS=""
	for i in $(seq "$1"); do
		runuser -u stormer -- "$WORK/storm" /tmp/storm/f "$2" > "$WORK/log/$3-storm$i.out" &
		STORM_PIDS="$STORM_PIDS $!"
	done
}

storm_total() {
	cat "$WORK/log/$1"-storm*.out 2>/dev/null | awk '{ s += $1 } END { print s + 0 }'
}

# plugin_conf <dir> <name> <path> <format> <args>
plugin_conf() {
	cat > "$1/plugins.d/$2.conf" <<-EOF
	active = yes
	direction = out
	path = $3
	type = always
	args = $5
	format = $4
	EOF
	chmod 0640 "$1/plugins.d/$2.conf"
}

# plugin_pid <name>: pid of the plugin running under auditd
plugin_pid() {
	pgrep -P "$AUDITD_PID" -f "$1" | head -1
}

arm_rules() {
	"$1" -b "${BACKLOG:-8192}" > /dev/null
	"$1" -a always,exit -F arch=b64 -S openat -F uid="$SUID" -k storm > /dev/null
	"$1" -e 1 > /dev/null
}

# wait_sock <path>: wait up to 10 s for a listening socket
wait_sock() {
	local i
	for i in $(seq 100); do
		[ -S "$1" ] && return 0
		sleep 0.1
	done
	return 1
}

# probe_client <sock> <tag>: does a fresh client still get events?
probe_client() {
	python3 "$S/daemon-afclient.py" reader "$1" 4 "$WORK/log/$2-probe.txt" &
	local cp=$!
	sleep 0.5
	storm 1 1 "$2-probe"
	wait $STORM_PIDS $cp
	awk '{ for (i = 1; i <= NF; i++) if ($i ~ /^lines=/) print substr($i, 7) }' "$WORK/log/$2-probe.txt"
}

afunix_test() {
	local np b p actl d tag sock ppid ppid2 cpid i hwm ahwm lines total note
	setup_storm
	for np in "$@"; do
		for b in $(builds); do
			p=$(prefix "$b")
			actl=$p/sbin/auditctl
			audit_reset "$actl"
			tag=afunix-${CLIENT:-reader}-${INFMT:-binary}-$np-$b
			d=$ADROOT/ad-$tag
			write_auditd_conf "$d"
			sock=$WORK/af-$b.sock
			rm -f "$sock"
			plugin_conf "$d" af_unix "$p/sbin/audisp-af_unix" "${INFMT:-binary}" \
				"0666 $sock ${OUTFMT:-string}${QD:+ $QD}"
			if ! start_auditd "$b" "$d" || ! wait_sock "$sock"; then
				echo "| afunix | $np | $b | start | - | - | - | - | - | - | - | no auditd or no socket |"
				[ -n "${AUDITD_PID:-}" ] && stop_auditd
				continue
			fi
			ppid=$(plugin_pid audisp-af_unix)
			arm_rules "$actl"
			python3 "$S/daemon-afclient.py" "${CLIENT:-reader}" "$sock" "$((DUR + 3))" \
				"$WORK/log/$tag-client.txt" &
			cpid=$!
			sleep 0.5
			storm "$np" "$DUR" "$tag"
			for i in $(seq "$DUR"); do
				echo "$i plugin_rss=$(proc_kb "$ppid" VmRSS) auditd_rss=$(proc_kb "$AUDITD_PID" VmRSS) backlog=$(status_field "$actl" backlog) lost=$(status_field "$actl" lost)" \
					>> "$WORK/log/$tag-samples"
				sleep 1
			done
			wait $STORM_PIDS $cpid
			hwm=$(proc_kb "$ppid" VmHWM)
			ahwm=$(proc_kb "$AUDITD_PID" VmHWM)
			lines=$(probe_client "$sock" "$tag")
			ppid2=$(plugin_pid audisp-af_unix)
			"$actl" -e 0 > /dev/null
			total=$(storm_total "$tag")
			kill -USR1 "$ppid2" 2>/dev/null
			sleep 0.5
			cp /run/audit/af_unix.state "$WORK/log/$tag-af_unix.state" 2>/dev/null
			stop_auditd
			T_WALL=$DUR T_USER=- T_SYS=- T_RSS=$hwm T_EXIT=$AUDITD_EXIT
			T_ERR=$(wc -l < "$WORK/log/auditd-$b-$(basename "$d").out")
			T_SAN=$(san_count "auditd-$b-$(basename "$d")")
			note="opens $total; client: $(cat "$WORK/log/$tag-client.txt" 2>/dev/null); probe lines $lines; plugin pid $ppid -> ${ppid2:-gone}; auditd HWM $((ahwm / 1024)) MB"
			row "afunix ${CLIENT:-reader} in=${INFMT:-binary} out=${OUTFMT:-string}" "$np" "$b" storm "$note"
			rm -rf "$d/log"
			audit_reset "$actl"
		done
	done
}

afkill_test() {
	local b p actl d tag sock ppid ppid2 lines i
	setup_storm
	for b in $(builds); do
		p=$(prefix "$b")
		actl=$p/sbin/auditctl
		audit_reset "$actl"
		tag=afkill-$b
		d=$ADROOT/ad-$tag
		write_auditd_conf "$d"
		sock=$WORK/af-$b.sock
		rm -f "$sock"
		plugin_conf "$d" af_unix "$p/sbin/audisp-af_unix" binary "0666 $sock string"
		start_auditd "$b" "$d" && wait_sock "$sock" || { echo "| afkill | 1 | $b | start | failed |"; continue; }
		arm_rules "$actl"
		ppid=$(plugin_pid audisp-af_unix)
		kill -KILL "$ppid"
		# auditd restarts a dead plugin when the next event arrives
		storm 1 2 "$tag-wake"
		wait $STORM_PIDS
		for i in $(seq 50); do
			ppid2=$(plugin_pid audisp-af_unix)
			[ -n "$ppid2" ] && [ "$ppid2" != "$ppid" ] && break
			sleep 0.1
		done
		sleep 1
		ppid2=$(plugin_pid audisp-af_unix)
		lines=$(probe_client "$sock" "$tag")
		"$actl" -e 0 > /dev/null
		stop_auditd
		T_WALL=- T_USER=- T_SYS=- T_RSS=0 T_EXIT=$AUDITD_EXIT
		T_ERR=$(wc -l < "$WORK/log/auditd-$b-$(basename "$d").out")
		T_SAN=$(san_count "auditd-$b-$(basename "$d")")
		row afkill 1 "$b" "kill -9 plugin" "plugin pid $ppid -> ${ppid2:-none}; socket file $( [ -S "$sock" ] && echo present || echo missing); probe lines after restart ${lines:-0}"
		audit_reset "$actl"
	done
}

syslog_test() {
	local np b p actl d tag ppid hwm cpu0 cpu1 total hz i
	hz=$(getconf CLK_TCK)
	setup_storm
	for np in "$@"; do
		for b in $(builds); do
			p=$(prefix "$b")
			actl=$p/sbin/auditctl
			audit_reset "$actl"
			tag=syslog-$np-$b
			d=$ADROOT/ad-$tag
			write_auditd_conf "$d"
			plugin_conf "$d" syslog "$p/sbin/audisp-syslog" string "LOG_INFO LOG_LOCAL5"
			start_auditd "$b" "$d" || continue
			sleep 0.5
			ppid=$(plugin_pid audisp-syslog)
			arm_rules "$actl"
			cpu0=$(proc_cpu "$ppid")
			storm "$np" "$DUR" "$tag"
			for i in $(seq "$DUR"); do
				echo "$i plugin_rss=$(proc_kb "$ppid" VmRSS) backlog=$(status_field "$actl" backlog)" >> "$WORK/log/$tag-samples"
				sleep 1
			done
			wait $STORM_PIDS
			cpu1=$(proc_cpu "$ppid")
			hwm=$(proc_kb "$ppid" VmHWM)
			"$actl" -e 0 > /dev/null
			total=$(storm_total "$tag")
			stop_auditd
			T_WALL=$DUR T_USER=- T_SYS=- T_RSS=$hwm T_EXIT=$AUDITD_EXIT
			T_ERR=$(wc -l < "$WORK/log/auditd-$b-$(basename "$d").out")
			T_SAN=$(san_count "auditd-$b-$(basename "$d")")
			row syslog "$np" "$b" storm "opens $total; plugin cpu $(((cpu1 - cpu0) / hz)) s; plugin pid $ppid alive after: $(kill -0 "$ppid" 2>/dev/null && echo yes || echo no)"
			rm -rf "$d/log"
			audit_reset "$actl"
		done
	done
}

case $test in
audisp-afunix) afunix_test "$@" ;;
audisp-afkill) afkill_test ;;
audisp-syslog) syslog_test "$@" ;;
*)
	echo "unknown test $test" >&2
	exit 1
	;;
esac
