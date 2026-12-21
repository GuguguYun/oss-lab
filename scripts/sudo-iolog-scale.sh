#!/bin/bash
# sudo I/O log tools at scale: sudoreplay -l / replay, sudo_logsrvd + sudo_sendlog.
#
# usage: BUILDS="name=dir ..." WORK=dir GEN=sudo-iolog-gen.py sudo-iolog-scale.sh TEST SIZE...
# Each build dir holds sudoreplay, sudo_logsrvd and sudo_sendlog.
# Prints markdown table rows; logs go to $WORK/log.
# The logsrvd tests must run as root (they start servers and raise the fd limit).

set -u
test=$1
shift
sizes="$*"
mkdir -p "$WORK/log"
LIMIT=${LIMIT:-600}
export ASAN_OPTIONS=${ASAN_OPTIONS:-detect_leaks=1:abort_on_error=0}
export UBSAN_OPTIONS=${UBSAN_OPTIONS:-print_stacktrace=1}

san_count() {
	grep -cE 'ERROR: (AddressSanitizer|LeakSanitizer)|runtime error:' "$1" 2>/dev/null || true
}

# run NAME CMD...: time CMD with stdout to $WORK/log/NAME.out, stderr to .err.
# Sets: secs, rss_mb, cpu (user + sys), rc, errl, san, outl, outsha.
run() {
	local name=$1
	shift
	local tf="$WORK/log/$name.time"
	rm -f "$tf"
	timeout -k 10 "$LIMIT" /usr/bin/time -f '%e %M %U %S' -o "$tf" "$@" \
		> "$WORK/log/$name.out" 2> "$WORK/log/$name.err" < /dev/null
	rc=$?
	[ $rc = 124 ] && rc="timeout"
	if [ -s "$tf" ]; then
		read -r secs rss usr sys < <(tail -1 "$tf")
		rss_mb=$(awk -v k="$rss" 'BEGIN { printf "%.1f", k / 1024 }')
		cpu=$(awk -v u="$usr" -v s="$sys" 'BEGIN { printf "%.2f", u + s }')
	else
		secs="-"
		rss_mb="-"
		cpu="-"
	fi
	# /usr/bin/time writes "Command terminated by signal N" into its file.
	if grep -q 'terminated by signal' "$tf" 2>/dev/null; then
		rc="sig $(grep -o 'signal [0-9]*' "$tf" | head -1 | cut -d' ' -f2)"
	fi
	errl=$(wc -l < "$WORK/log/$name.err")
	san=$(san_count "$WORK/log/$name.err")
	outl=$(wc -l < "$WORK/log/$name.out")
	outsha=$(sha256sum < "$WORK/log/$name.out" | cut -c1-8)
}

row() {
	# row TEST N BUILD [extra]
	echo "| $1 | $2 | $3 | $secs | $rss_mb | $rc | $errl | $san | $outl / $outsha | ${4:-} |"
}

each_build() {
	for b in $BUILDS; do
		echo "${b%%=*} ${b#*=}"
	done
}

# ---------------------------------------------------------------- sudoreplay -l

list_exprs() {
	# name|expression (word split on spaces, @ joins words of one argument)
	cat <<-'EOF'
	all|
	user|user u7
	command|command cmd1[0-9]$
	cwd|cwd /home/u3
	dates|fromdate 2025-06-20 todate 2025-06-25
	combo|( user u1 or user u2 ) and ! tty /dev/pts/3
	runas|host host3 runas www-data group adm
	orplain|user u1 or user u2
	orsub|user u1 or ( user u2 )
	ornot|user u3 or ! ( user u1 or user u2 )
	EOF
}

list_run() {
	# list_run TEST N ROOT [exprs-filter]
	local t=$1 n=$2 root=$3 filter=${4:-[^|]+}
	list_exprs | grep -E "^($filter)\|" | while IFS='|' read -r ename expr; do
		read -ra words <<< "$expr"
		while read -r bname bdir; do
			run "$t-$n-$ename-$bname" "$bdir/sudoreplay" -d "$root" -l "${words[@]}"
			row "$t:$ename" "$n" "$bname"
		done < <(each_build)
	done
}

t_list() {
	# list-seq / list-flat / list-userdate / list-legacy / list-json
	local layout=seq fmt=both
	case $test in
	list-flat) layout=flat ;;
	list-userdate) layout=userdate ;;
	list-legacy) fmt=legacy ;;
	list-json) fmt=json ;;
	esac
	for n in $sizes; do
		local root="$WORK/io-$n"
		rm -rf "$root"
		local g0=$SECONDS
		python3 "$GEN" sessions "$root" "$n" $layout --format $fmt
		echo "| _generate_ | $n | - | $((SECONDS - g0)) | - | - | - | - | $(find "$root" -name timing | wc -l) sessions | $layout, $fmt |"
		if [ "$test" = list-seq ]; then
			list_run "$test" "$n" "$root"
		else
			list_run "$test" "$n" "$root" 'all|user|combo'
		fi
		rm -rf "$root"
	done
}

t_list_expr() {
	# K terms joined with "or" against 10000 sessions
	local root="$WORK/io-expr"
	rm -rf "$root"
	python3 "$GEN" sessions "$root" 10000 seq
	for k in $sizes; do
		local words=(user u1)
		for ((i = 0; i < k; i++)); do words+=(or user "x$i"); done
		while read -r bname bdir; do
			run "$test-$k-$bname" "$bdir/sudoreplay" -d "$root" -l "${words[@]}"
			row "$test (10000 sessions)" "$k" "$bname"
		done < <(each_build)
	done
	rm -rf "$root"
}

t_expr_nest() {
	# D nested parentheses around one term
	local root="$WORK/io-nest"
	rm -rf "$root"
	python3 "$GEN" sessions "$root" 10 seq
	for d in $sizes; do
		local words=()
		for ((i = 0; i < d; i++)); do words+=("("); done
		words+=(user u1)
		for ((i = 0; i < d; i++)); do words+=(")"); done
		while read -r bname bdir; do
			run "$test-$d-$bname" "$bdir/sudoreplay" -d "$root" -l "${words[@]}"
			row "$test" "$d" "$bname"
		done < <(each_build)
	done
	rm -rf "$root"
}

t_deep() {
	for d in $sizes; do
		local root="$WORK/io-deep-$d"
		rm -rf "$root"
		python3 "$GEN" deep "$root" "$d"
		while read -r bname bdir; do
			run "$test-$d-$bname" "$bdir/sudoreplay" -d "$root" -l
			row "$test" "$d" "$bname" "$(head -c 120 "$WORK/log/$test-$d-$bname.err" | tr '\n|' '  ')"
		done < <(each_build)
		rm -rf "$root"
	done
}

# ---------------------------------------------------------------- sudoreplay replay

replay_one() {
	# replay_one TEST SIZE DIR [sudoreplay options]: replay DIR on each build.
	local t=$1 n=$2 dir=$3
	shift 3
	local want tsz
	want=$(sha256sum < "$dir/ttyout" | cut -c1-8)
	tsz=$(stat -c %s "$dir/ttyout")
	while read -r bname bdir; do
		run "$t-$n-$bname" "$bdir/sudoreplay" "$@" "$dir"
		# Output = "Replaying sudo session: CMD ARGS" (flushed, no newline),
		# ttyout as is, then the buffered "\r\n" at exit.
		local f="$WORK/log/$t-$n-$bname.out" got ok=same osz hsz
		osz=$(stat -c %s "$f")
		hsz=$((osz - tsz - 2))
		if [ $hsz -lt 24 ] || [ "$(head -c 24 "$f")" != "Replaying sudo session: " ] ||
			[ "$(tail -c 2 "$f" | od -An -tx1 | tr -d ' ')" != 0d0a ]; then
			ok="DIFFERS (output $osz bytes, ttyout $tsz)"
		else
			got=$(tail -c +$((hsz + 1)) "$f" | head -c "$tsz" | sha256sum | cut -c1-8)
			[ "$got" = "$want" ] || ok="DIFFERS (ttyout $want, replay $got)"
		fi
		row "$t" "$n" "$bname" "body vs ttyout: $ok"
		rm -f "$WORK/log/$t-$n-$bname.out"
	done < <(each_build)
}

t_replay_mb() {
	for mb in $sizes; do
		local dir="$WORK/long-$mb"
		python3 "$GEN" long "$dir" "$mb" 4096
		replay_one "$test" "${mb}MB-4K" "$dir" -m 0
		replay_one "$test-s" "${mb}MB-4K" "$dir" -s 100000
		rm -rf "$dir"
	done
}

t_replay_records() {
	for n in $sizes; do
		local dir="$WORK/rec-$n"
		python3 "$GEN" records "$dir" "$n"
		replay_one "$test" "$n" "$dir" -m 0
		rm -rf "$dir"
	done
}

t_replay_winsize() {
	# winsize and suspend/resume records after every 64-byte output record
	for mb in $sizes; do
		local dir="$WORK/ws-$mb"
		python3 "$GEN" long "$dir" "$mb" 64 --winsize-every 1 --suspend-every 1
		replay_one "$test" "${mb}MB-64B" "$dir" -m 0
		rm -rf "$dir"
	done
}

# ---------------------------------------------------------------- logsrvd

port_base=31000

wait_port() {
	for _ in $(seq 1 100); do
		ss -ltn | grep -q ":$1 " && return 0
		sleep 0.1
	done
	return 1
}

# start_srv NAME BUILDDIR PORT [extra config lines...]; sets srv_pid
start_srv() {
	local name=$1 bdir=$2 port=$3
	shift 3
	local d="$WORK/srv-$name"
	rm -rf "$d"
	# With a relay configured, logsrvd exits at startup unless
	# relay_dir/outgoing exists (logsrvd_queue_scan).
	mkdir -p "$d/store" "$d/relay/incoming" "$d/relay/outgoing"
	{
		echo "[server]"
		echo "listen_address = 127.0.0.1:$port${TLS:+(tls)}"
		echo "pid_file = $d/pid"
		echo "server_log = stderr"
		echo "timeout = 120"
		if [ -n "${TLS:-}" ]; then
			echo "tls_cert = $WORK/tls/cert.pem"
			echo "tls_key = $WORK/tls/key.pem"
			echo "tls_verify = false"
		fi
		printf '%s\n' "$@"
		echo "[iolog]"
		echo "iolog_dir = $d/store"
		echo "iolog_file = %{seq}"
		echo "[eventlog]"
		echo "log_type = logfile"
		echo "[logfile]"
		echo "path = $d/events.log"
	} > "$d/conf"
	"$bdir/sudo_logsrvd" -n -f "$d/conf" > "$d/stdout" 2> "$d/stderr" &
	srv_pid=$!
	wait_port "$port" || echo "logsrvd $name did not listen on $port" >&2
}

# The [relay] section has to come before [iolog]; start_srv prints the
# extra lines right after [server].
relay_conf() {
	# relay_conf PORT STORE_FIRST DIR
	printf '%s\n' "[relay]" "relay_host = 127.0.0.1:$1" "store_first = $2" \
		"relay_dir = $3" "retry_interval = 1"
}

proc_kb() {
	awk -v k="$2:" '$1 == k { print $2 }' "/proc/$1/status" 2>/dev/null
}

proc_cpu() {
	# user + sys seconds of a running process
	awk -v hz="$(getconf CLK_TCK)" '{ printf "%.2f", ($14 + $15) / hz }' "/proc/$1/stat" 2>/dev/null
}

stop_srv() {
	# stop_srv PID NAME: SIGTERM, wait, keep stderr
	kill -TERM "$1" 2>/dev/null
	for _ in $(seq 1 100); do
		kill -0 "$1" 2>/dev/null || break
		sleep 0.1
	done
	kill -KILL "$1" 2>/dev/null
	wait "$1" 2>/dev/null
}

mk_tls() {
	[ -f "$WORK/tls/cert.pem" ] && return
	mkdir -p "$WORK/tls"
	openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=localhost \
		-addext subjectAltName=IP:127.0.0.1,DNS:localhost \
		-keyout "$WORK/tls/key.pem" -out "$WORK/tls/cert.pem" 2>/dev/null
}

small_log() {
	[ -d "$WORK/small" ] && return
	python3 "$GEN" long "$WORK/small" 1 4096
	# 1 MB is a bit much for thousands of clients, cut to 64 KB.
	head -c 65536 "$WORK/small/ttyout" > "$WORK/small/t" && mv "$WORK/small/t" "$WORK/small/ttyout"
	printf '4 0.000001 4096\n%.0s' $(seq 1 16) > "$WORK/small/timing"
}

count_store() {
	find "$1" -name timing 2>/dev/null | wc -l
}

srv_row() {
	# srv_row TEST N BUILD PID STORE EXTRA
	local hwm rssk
	hwm=$(proc_kb "$4" VmHWM)
	rssk=$(proc_kb "$4" VmRSS)
	echo "| $1 | $2 | $3 | $secs | $rss_mb | $rc | $errl | $san | $(count_store "$5") stored | logsrvd RSS $((${rssk:-0} / 1024)) MB, peak $((${hwm:-0} / 1024)) MB${6:+; $6} |"
}

srv_tail() {
	# srv_tail NAME BUILD: sanitizer reports and error lines from a stopped server
	local f="$WORK/srv-$1/stderr"
	cp "$f" "$WORK/log/srv-$1-$2.err" 2>/dev/null
	local s e
	s=$(san_count "$f")
	e=$(grep -vc '^$' "$f" 2>/dev/null || true)
	echo "| $test (server exit) | - | $2 | - | - | - | $e | $s | - | logsrvd stderr after SIGTERM |"
}

send() {
	# send NAME BUILDDIR PORT N [dir]
	local n=$4 dir=${5:-$WORK/small}
	local tls=()
	[ -n "${TLS:-}" ] && tls=(-n -b "$WORK/tls/cert.pem" -c "$WORK/tls/cert.pem" -k "$WORK/tls/key.pem")
	if [ "$n" -gt 1 ]; then
		run "$1" "$2/sudo_sendlog" "${tls[@]}" -h 127.0.0.1 -p "$3" -t "$n" "$dir"
	else
		run "$1" "$2/sudo_sendlog" "${tls[@]}" -h 127.0.0.1 -p "$3" "$dir"
	fi
}

t_logsrvd_par() {
	# N clients at once (sudo_sendlog -t N), local store, plain or TLS
	ulimit -n 1048576
	small_log
	[ -n "${TLS:-}" ] && mk_tls
	while read -r bname bdir; do
		for n in $sizes; do
			port=$((port_base++))
			start_srv "$bname-$n" "$bdir" $port
			send "$test-$n-$bname" "$bdir" $port "$n"
			sleep 1
			srv_row "$test" "$n" "$bname" $srv_pid "$WORK/srv-$bname-$n/store" \
				"sudo_sendlog CPU ${cpu}s, logsrvd CPU $(proc_cpu $srv_pid)s; $(grep -o '[0-9]* I/O logs* transmitted[^\n]*' "$WORK/log/$test-$n-$bname.out" | head -1)"
			stop_srv $srv_pid
			srv_tail "$bname-$n" "$bname"
			rm -rf "$WORK/srv-$bname-$n/store"
		done
	done < <(each_build)
}

t_logsrvd_rounds() {
	# ROUNDS x 500 clients against one server: does its memory keep growing?
	ulimit -n 1048576
	small_log
	local per=500
	while read -r bname bdir; do
		for r in $sizes; do
			port=$((port_base++))
			start_srv "$bname-r$r" "$bdir" $port
			local first="" mid="" i
			for ((i = 1; i <= r; i++)); do
				send "$test-$r-$bname-$i" "$bdir" $port $per
				local now
				now=$(proc_kb $srv_pid VmRSS)
				[ $i = 1 ] && first=$now
				[ $i = $(((r + 1) / 2)) ] && mid=$now
			done
			sleep 1
			local last
			last=$(proc_kb $srv_pid VmRSS)
			local per_s
			per_s=$(awk -v a="$first" -v b="$last" -v n=$(((r - 1) * per)) \
				'BEGIN { if (n > 0) printf "%.2f", (b - a) / n; else print "-" }')
			srv_row "$test ($per per round)" "$r rounds" "$bname" $srv_pid "$WORK/srv-$bname-r$r/store" \
				"RSS after round 1 / mid / last: $((first / 1024)) / $((mid / 1024)) / $((last / 1024)) MB, $per_s KB per session"
			stop_srv $srv_pid
			srv_tail "$bname-r$r" "$bname"
			rm -rf "$WORK/srv-$bname-r$r/store"
		done
	done < <(each_build)
}

t_logsrvd_relay() {
	# logsrvd-journal: store_first = true; logsrvd-relay: relay right away.
	ulimit -n 1048576
	small_log
	local first=false
	[ "$test" = logsrvd-journal ] && first=true
	while read -r bname bdir; do
		for n in $sizes; do
			local pb=$((port_base++)) pa=$((port_base++))
			start_srv "$bname-$n-B" "$bdir" $pb
			local pid_b=$srv_pid
			start_srv "$bname-$n-A" "$bdir" $pa "$(relay_conf $pb $first "$WORK/srv-$bname-$n-A/relay")"
			local pid_a=$srv_pid
			send "$test-$n-$bname" "$bdir" $pa "$n"
			# Give the relay time to drain its journal.
			local w=0
			while [ $w -lt 120 ]; do
				[ "$(count_store "$WORK/srv-$bname-$n-B/store")" -ge "$n" ] && break
				sleep 1
				w=$((w + 1))
			done
			local left
			left=$(find "$WORK/srv-$bname-$n-A/relay" -type f 2>/dev/null | wc -l)
			srv_row "$test" "$n" "$bname" $pid_a "$WORK/srv-$bname-$n-B/store" \
				"relay peak $(($(proc_kb $pid_b VmHWM) / 1024)) MB, $left files left in relay_dir, waited ${w}s, A stored $(count_store "$WORK/srv-$bname-$n-A/store")"
			stop_srv $pid_a
			stop_srv $pid_b
			srv_tail "$bname-$n-A" "$bname"
			srv_tail "$bname-$n-B" "$bname"
			rm -rf "$WORK/srv-$bname-$n-A" "$WORK/srv-$bname-$n-B"
		done
	done < <(each_build)
}

t_logsrvd_long() {
	# One long session through sudo_sendlog -> logsrvd, then replay the copy.
	# logsrvd-winsize: winsize + suspend records after every 64-byte record.
	ulimit -n 1048576
	for mb in $sizes; do
		local dir="$WORK/long-$mb"
		if [ "$test" = logsrvd-winsize ]; then
			python3 "$GEN" long "$dir" "$mb" 64 --winsize-every 1 --suspend-every 1
		else
			python3 "$GEN" long "$dir" "$mb" 4096
		fi
		local want
		want=$(sha256sum < "$dir/ttyout" | cut -c1-8)
		local wantt
		wantt=$(wc -l < "$dir/timing")
		while read -r bname bdir; do
			port=$((port_base++))
			start_srv "$bname-$mb" "$bdir" $port
			send "$test-$mb-$bname" "$bdir" $port 1 "$dir"
			sleep 1
			local sdir
			sdir=$(dirname "$(find "$WORK/srv-$bname-$mb/store" -name timing | head -1)")
			local got="missing" gott="-"
			if [ -f "$sdir/ttyout" ]; then
				got=$(sha256sum < "$sdir/ttyout" | cut -c1-8)
				gott=$(wc -l < "$sdir/timing")
			fi
			srv_row "$test" "${mb}MB" "$bname" $srv_pid "$WORK/srv-$bname-$mb/store" \
				"ttyout $want -> $got, timing lines $wantt -> $gott"
			stop_srv $srv_pid
			srv_tail "$bname-$mb" "$bname"
			rm -rf "$WORK/srv-$bname-$mb"
		done < <(each_build)
		rm -rf "$dir"
	done
}

case $test in
list-seq | list-flat | list-userdate | list-legacy | list-json) t_list ;;
list-expr) t_list_expr ;;
expr-nest) t_expr_nest ;;
deep) t_deep ;;
replay-mb) t_replay_mb ;;
replay-records) t_replay_records ;;
replay-winsize) t_replay_winsize ;;
logsrvd-par) t_logsrvd_par ;;
logsrvd-tls) TLS=1 t_logsrvd_par ;;
logsrvd-rounds) t_logsrvd_rounds ;;
logsrvd-journal | logsrvd-relay) t_logsrvd_relay ;;
logsrvd-long | logsrvd-winsize) t_logsrvd_long ;;
*)
	echo "unknown test $test" >&2
	exit 2
	;;
esac
