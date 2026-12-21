# daemon-lib.sh - helpers for the audit-userspace daemon tests (source it, run as root)
#
# Needs: BUILDS="name=prefix ..." (prefix/sbin holds auditctl, auditd, plugins)
#        WORK=<scratch dir>
# A build named "ubuntu" uses the distro auditd (prefix /usr).

S=${S:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}
mkdir -p "$WORK/log" "$WORK/asan"
# auditd refuses log directories with a non-root owner anywhere in the path
ADROOT=${ADROOT:-/mnt/ad}
mkdir -p "$ADROOT" && chown root:root "$ADROOT" && chmod 0755 "$ADROOT"

# prefix <build>: print the install prefix of a build
prefix() {
	local kv
	for kv in $BUILDS; do
		[ "${kv%%=*}" = "$1" ] && { echo "${kv#*=}"; return; }
	done
	return 1
}

builds() {
	local kv
	for kv in $BUILDS; do echo "${kv%%=*}"; done
}

san_env() {
	echo "ASAN_OPTIONS=log_path=$WORK/asan/$1:detect_leaks=1:abort_on_error=0"
	echo "UBSAN_OPTIONS=print_stacktrace=1:log_path=$WORK/asan/$1-ubsan"
}

# san_count <tag>: number of sanitizer reports written for a tag
san_count() {
	cat "$WORK/asan/$1".* "$WORK/asan/$1"-ubsan.* 2>/dev/null |
		grep -cE 'ERROR: (Address|Leak)Sanitizer|runtime error:'
}

# run <tag> <timeout> <cmd...>: time a command.
# Sets T_WALL T_USER T_SYS T_RSS(KB) T_EXIT T_ERR T_SAN
run() {
	local tag=$1 tmo=$2
	shift 2
	env $(san_env "$tag") /usr/bin/time -f '%e %U %S %M %x' \
		-o "$WORK/log/$tag.time" timeout -k 10 "$tmo" "$@" \
		> "$WORK/log/$tag.out" 2> "$WORK/log/$tag.err"
	T_EXIT=$?
	if [ -s "$WORK/log/$tag.time" ]; then
		read -r T_WALL T_USER T_SYS T_RSS _ < <(tail -1 "$WORK/log/$tag.time")
		grep -q 'terminated by signal' "$WORK/log/$tag.time" &&
			T_EXIT="sig$(grep -o 'signal [0-9]*' "$WORK/log/$tag.time" | cut -d' ' -f2)"
	else
		T_WALL=timeout T_USER=- T_SYS=- T_RSS=0
	fi
	[ "$T_EXIT" = 124 ] && T_WALL="timeout($tmo)"
	T_ERR=$(wc -l < "$WORK/log/$tag.err")
	T_SAN=$(san_count "$tag")
}

# row <test> <n> <build> <step> <note>
row() {
	echo "| $1 | $2 | $3 | $4 | $T_WALL | $T_USER | $T_SYS | $((T_RSS / 1024)) | $T_EXIT | $T_ERR | $T_SAN | $5 |"
}

table_head() {
	echo "| test | n | build | step | wall s | user s | sys s | max RSS MB | exit | stderr lines | san reports | note |"
	echo "|---|---|---|---|---|---|---|---|---|---|---|---|"
}

# audit_reset <auditctl>: delete all rules, disable auditing
audit_reset() {
	"$1" -D > /dev/null 2>&1
	"$1" -e 0 > /dev/null 2>&1
}

# status_field <auditctl> <name>: one field of auditctl -s
status_field() {
	"$1" -s 2>/dev/null | awk -v k="$2" '$1 == k { print $2 }'
}

# write_auditd_conf <dir> : auditd.conf for a private log dir and plugin dir.
# Honors MLF (max_log_file MB), NLOGS, MLFA (max_log_file_action),
# FLUSH, FREQ, QDEPTH, LOGFMT.
write_auditd_conf() {
	local d=$1
	mkdir -p "$d/log" "$d/plugins.d"
	cat > "$d/auditd.conf" <<-EOF
	local_events = yes
	write_logs = yes
	log_file = $d/log/audit.log
	log_group = root
	log_format = ${LOGFMT:-ENRICHED}
	flush = ${FLUSH:-INCREMENTAL_ASYNC}
	freq = ${FREQ:-50}
	max_log_file = ${MLF:-200}
	num_logs = ${NLOGS:-50}
	priority_boost = 4
	name_format = NONE
	max_log_file_action = ${MLFA:-ROTATE}
	space_left = 75
	space_left_action = SYSLOG
	verify_email = no
	action_mail_acct = root
	admin_space_left = 50
	admin_space_left_action = SYSLOG
	disk_full_action = SYSLOG
	disk_error_action = SYSLOG
	q_depth = ${QDEPTH:-2000}
	overflow_action = SYSLOG
	max_restarts = 10
	plugin_dir = $d/plugins.d
	end_of_event_timeout = 2
	EOF
	chmod 0640 "$d/auditd.conf"
	chmod 0750 "$d/plugins.d"
}

# start_auditd <build> <confdir>: start auditd -n in the background and wait
# until the kernel knows its pid. Sets AUDITD_PID. Returns 1 on failure.
start_auditd() {
	local b=$1 d=$2 p i
	p=$(prefix "$b")
	env $(san_env "auditd-$b-$(basename "$d")") "$p/sbin/auditd" -n -c "$d" \
		> "$WORK/log/auditd-$b-$(basename "$d").out" 2>&1 &
	AUDITD_PID=$!
	for i in $(seq 100); do
		[ "$(status_field "$p/sbin/auditctl" pid)" = "$AUDITD_PID" ] && return 0
		kill -0 "$AUDITD_PID" 2>/dev/null || break
		sleep 0.1
	done
	echo "auditd $b did not start" >&2
	tail -20 "$WORK/log/auditd-$b-$(basename "$d").out" >&2
	return 1
}

# stop_auditd: SIGTERM and wait (max 60 s). Sets AUDITD_EXIT.
stop_auditd() {
	local i
	kill -TERM "$AUDITD_PID" 2>/dev/null
	for i in $(seq 600); do
		kill -0 "$AUDITD_PID" 2>/dev/null || break
		sleep 0.1
	done
	if kill -0 "$AUDITD_PID" 2>/dev/null; then
		AUDITD_EXIT=hang
		kill -KILL "$AUDITD_PID"
	fi
	wait "$AUDITD_PID"
	[ "${AUDITD_EXIT:-}" = hang ] || AUDITD_EXIT=$?
}

# proc_cpu <pid>: utime+stime in clock ticks
proc_cpu() {
	awk '{ print $14 + $15 }' "/proc/$1/stat" 2>/dev/null || echo 0
}

# proc_kb <pid> <field>: VmRSS / VmHWM in kB
proc_kb() {
	awk -v f="$2:" '$1 == f { print $2 }' "/proc/$1/status" 2>/dev/null || echo 0
}

# children_of <pid>: direct child pids
children_of() {
	cat "/proc/$1/task/"*/children 2>/dev/null
}
