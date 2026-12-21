#!/bin/bash
# daemon-scale.sh <test> <sizes...> - audit-userspace scale tests (run as root)
#
# tests:
#   rules-<kind> N...   auditctl -R / -l / -D with N rules of a kind
#                       (kinds of daemon-rules.py)
#   augenrules N...     augenrules --check / --load over N files in rules.d
#   longline            rules lines around auditctl's 6144 byte line buffer
#   auditd P...         P storm processes against a running auditd for DUR s
#                       (env: DUR MLF NLOGS MLFA FLUSH EXTRA BACKLOG)
#   audisp-*            plugin tests in daemon-audisp.sh
# Prints markdown table rows on stdout.
set -u
S=$(cd "$(dirname "$0")" && pwd)
. "$S/daemon-lib.sh"

test=$1
shift
TMO=${TMO:-1800}

rules_test() {
	local kind=$1 n b p actl tag cnt
	shift
	case $kind in
	watch | path | dir | mixed)
		python3 "$S/daemon-rules.py" --mkfiles "${@: -1}" "$WORK/tree"
		;;
	esac
	for n in "$@"; do
		# -c: keep going after a failed rule (duplicates); it only works inside the file
		{ echo "-c"; python3 "$S/daemon-rules.py" "$kind" "$n" "$WORK/tree"; } > "$WORK/rules-$kind-$n"
		for b in $(builds); do
			p=$(prefix "$b")
			actl=$p/sbin/auditctl
			audit_reset "$actl"
			tag=rules-$kind-$n-$b

			run "$tag-load" "$TMO" "$actl" -R "$WORK/rules-$kind-$n"
			row "rules-$kind" "$n" "$b" "-R" "$(journalctl -t auditctl --since "-$(awk '{ print int($1) + 5 }' <<< "$T_WALL")s" --no-pager -q 2>/dev/null | grep -c 'error in line') line errors (syslog)"

			run "$tag-list" "$TMO" "$actl" -l
			cnt=$(grep -vc '^No rules' "$WORK/log/$tag-list.out")
			row "rules-$kind" "$n" "$b" "-l" "$cnt rules, md5 $(md5sum < "$WORK/log/$tag-list.out" | cut -c1-8)"

			run "$tag-del" "$TMO" "$actl" -D
			cnt=$("$actl" -l 2>/dev/null | grep -vc '^No rules')
			row "rules-$kind" "$n" "$b" "-D" "$cnt rules left"
			audit_reset "$actl"
		done
	done
}

# augenrules_test N...: N files of 20 rules each, half of them repeated
# across files, comments, CRLF endings, -D/-b/-e lines in every file.
augenrules_test() {
	local n b p tag cnt
	for n in "$@"; do
		rm -rf /etc/audit/rules.d
		mkdir -p /etc/audit/rules.d
		python3 - "$n" <<-'EOF'
		import sys
		n = int(sys.argv[1])
		for f in range(n):
		    with open("/etc/audit/rules.d/%06d-gen.rules" % f, "w", newline="") as fp:
		        fp.write("## file %d\n-D\n-b 8192\n" % f)
		        if f == 0:
		            fp.write("-c\n")
		        for j in range(20):
		            # half of the uids repeat across files
		            uid = 100000 + (f * 20 + j if j % 2 else j)
		            end = "\r\n" if j % 5 == 0 else "\n"
		            fp.write("-a always,exit -F arch=b64 -S openat -F uid=%d -k g%d%s" % (uid, f, end))
		            fp.write("   # trailing comment line\n\n")
		        fp.write("-e 0\n")
		EOF
		for b in $(builds); do
			p=$(prefix "$b")
			audit_reset "$p/sbin/auditctl"
			rm -f /etc/audit/audit.rules /etc/audit/audit.rules.prev
			tag=augen-$n-$b
			run "$tag-check" "$TMO" "$p/sbin/augenrules" --check
			row augenrules "$n" "$b" --check "$(tail -1 "$WORK/log/$tag-check.out")"
			run "$tag-load" "$TMO" "$p/sbin/augenrules" --load
			cnt=$("$p/sbin/auditctl" -l 2>/dev/null | grep -vc '^No rules')
			row augenrules "$n" "$b" --load "$cnt rules loaded, $(wc -l < /etc/audit/audit.rules) lines, md5 $(md5sum < /etc/audit/audit.rules | cut -c1-8)"
			run "$tag-again" "$TMO" "$p/sbin/augenrules" --check
			row augenrules "$n" "$b" "--check again" "$(tail -1 "$WORK/log/$tag-again.out")"
			audit_reset "$p/sbin/auditctl"
		done
	done
}

# longline: rules whose line length is around LINE_SIZE (6144)
longline_test() {
	local b p f len tag cnt
	mkdir -p "$WORK/long"
	for len in 6000 6143 6144 6145 7000 13000; do
		f=$WORK/long/comment-$len.rules
		# a comment whose tail looks like a rule
		python3 -c "
import sys
n = $len
tail = ' -w /etc/hosts -p wa -k tail'
print('#' + 'x' * (n - 1 - len(tail)) + tail)
print('-w /etc/passwd -p wa -k after')" > "$f"
		f=$WORK/long/syscalls-$len.rules
		python3 -c "
n = $len
names = ['open','openat','close','read','write','unlink','unlinkat','rename','renameat','chmod','fchmod','chown','fchown','mkdir','rmdir','creat','truncate','ftruncate']
s = '-a always,exit -F arch=b64 -S ' + ','.join(names)
i = 0
while len(s) < n - 20:
    s += ',' + names[i % len(names)]
    i += 1
s += ' -k long'
print(s)
print('-w /etc/passwd -p wa -k after')" > "$f"
	done
	for f in "$WORK"/long/*.rules; do
		for b in $(builds); do
			p=$(prefix "$b")
			audit_reset "$p/sbin/auditctl"
			tag=long-$(basename "$f" .rules)-$b
			run "$tag" 60 "$p/sbin/auditctl" -R "$f"
			cnt=$("$p/sbin/auditctl" -l 2>/dev/null | grep -vc '^No rules')
			row longline "$(head -1 "$f" | wc -c)" "$b" "$(basename "$f")" \
				"$cnt rules; syslog: $(journalctl -t auditctl -n 2 --no-pager -q -o cat 2>/dev/null | tr '\n|' '  ' | head -c 200)"
			audit_reset "$p/sbin/auditctl"
		done
	done
}

# auditd_test P...: P parallel storm processes for DUR seconds
auditd_test() {
	local np b p actl d i pids total logged files bytes lost0 lost1 bl blmax
	local cpu0 cpu1 hwm rss tag hz
	hz=$(getconf CLK_TCK)
	id stormer > /dev/null 2>&1 || useradd -M -s /usr/sbin/nologin stormer
	local suid
	suid=$(id -u stormer)
	mkdir -p /tmp/storm && : > /tmp/storm/f && chmod 755 /tmp/storm && chmod 644 /tmp/storm/f
	for np in "$@"; do
		for b in $(builds); do
			p=$(prefix "$b")
			actl=$p/sbin/auditctl
			audit_reset "$actl"
			tag=auditd-$np-$b
			d=$ADROOT/ad-$tag
			write_auditd_conf "$d"
			if ! start_auditd "$b" "$d"; then
				echo "| auditd | $np | $b | start | - | - | - | - | - | - | - | did not start |"
				continue
			fi
			"$actl" -b "${BACKLOG:-8192}" > /dev/null
			[ -n "${BWT:-}" ] && "$actl" --backlog_wait_time "$BWT" > /dev/null
			if [ "${EXTRA:-0}" -gt 0 ]; then
				python3 "$S/daemon-rules.py" syscall "$EXTRA" "$WORK/tree" > "$WORK/extra.rules"
				"$actl" -R "$WORK/extra.rules" > /dev/null
			fi
			"$actl" -a always,exit -F arch=b64 -S openat -F uid="$suid" -k storm > /dev/null
			"$actl" -e 1 > /dev/null
			lost0=$(status_field "$actl" lost)
			cpu0=$(proc_cpu "$AUDITD_PID")
			pids=""
			for i in $(seq "$np"); do
				runuser -u stormer -- "$WORK/storm" /tmp/storm/f "${DUR:-20}" \
					> "$WORK/log/$tag-storm$i.out" &
				pids="$pids $!"
			done
			blmax=0
			for i in $(seq "${DUR:-20}"); do
				bl=$(status_field "$actl" backlog)
				[ "${bl:-0}" -gt "$blmax" ] && blmax=$bl
				rss=$(proc_kb "$AUDITD_PID" VmRSS)
				echo "$i backlog=$bl rss=$rss lost=$(status_field "$actl" lost)" >> "$WORK/log/$tag-samples"
				sleep 1
			done
			wait $pids
			"$actl" -e 0 > /dev/null
			# let auditd drain the backlog
			for i in $(seq 60); do
				[ "$(status_field "$actl" backlog)" = 0 ] && break
				sleep 1
			done
			sleep 3
			lost1=$(status_field "$actl" lost)
			cpu1=$(proc_cpu "$AUDITD_PID")
			hwm=$(proc_kb "$AUDITD_PID" VmHWM)
			"$p/sbin/auditctl" --signal state > /dev/null 2>&1
			cp /run/audit/auditd.state "$WORK/log/$tag.state" 2>/dev/null
			local apid=$AUDITD_PID
			stop_auditd
			sleep 1
			journalctl _PID="$apid" --no-pager -q -o cat > "$WORK/log/$tag.journal" 2>/dev/null
			local jl jrot jbig
			jl=$(wc -l < "$WORK/log/$tag.journal")
			jrot=$(grep -c 'rotating log files' "$WORK/log/$tag.journal")
			jbig=$(grep -c 'larger than max size' "$WORK/log/$tag.journal")
			total=$(cat "$WORK/log/$tag-storm"*.out | awk '{ s += $1 } END { print s }')
			logged=$(cat "$d"/log/audit.log* 2>/dev/null | grep -c '^type=SYSCALL.*key="storm"')
			files=$(ls "$d/log" | wc -l)
			bytes=$(du -sm "$d/log" | cut -f1)
			T_WALL=${DUR:-20} T_USER=- T_SYS=- T_RSS=$hwm T_EXIT=$AUDITD_EXIT
			T_ERR=$(wc -l < "$WORK/log/auditd-$b-$(basename "$d").out")
			T_SAN=$(san_count "auditd-$b-$(basename "$d")")
			row auditd "$np" "$b" "storm" \
				"opens $total, logged $logged ($(awk -v a="$logged" -v t="$total" 'BEGIN { if (t) printf "%.1f", 100 * a / t }')%), kernel lost $((lost1 - lost0)), backlog max $blmax, auditd cpu $(((cpu1 - cpu0) / hz)) s, $files files $bytes MB, syslog $jl lines ($jrot rotate, $jbig larger-than-max)"
			rm -rf "$d/log"
			audit_reset "$actl"
		done
	done
}

# ckpt_test P...: ausearch --checkpoint every CKI seconds while auditd rotates
# small logs; every storm event should be read exactly once.
ckpt_test() {
	local np b p actl d tag i suid total logged seen uniq runs fails
	id stormer > /dev/null 2>&1 || useradd -M -s /usr/sbin/nologin stormer
	suid=$(id -u stormer)
	mkdir -p /tmp/storm && : > /tmp/storm/f && chmod 755 /tmp/storm && chmod 644 /tmp/storm/f
	for np in "$@"; do
		for b in $(builds); do
			p=$(prefix "$b")
			actl=$p/sbin/auditctl
			audit_reset "$actl"
			tag=ckpt-$np-$b
			d=$ADROOT/ad-$tag
			MLF=${MLF:-1} NLOGS=${NLOGS:-99} write_auditd_conf "$d"
			start_auditd "$b" "$d" || continue
			"$actl" -b 8192 > /dev/null
			"$actl" -a always,exit -F arch=b64 -S openat -F uid="$suid" -k storm > /dev/null
			"$actl" -e 1 > /dev/null
			rm -f "$WORK/$tag.ckpt" "$WORK/log/$tag-seen"
			for i in $(seq "$np"); do
				runuser -u stormer -- "$WORK/storm" /tmp/storm/f "${DUR:-5}" > "$WORK/log/$tag-storm$i.out" &
			done
			runs=0 fails=0
			local end=$((SECONDS + ${DUR:-5} + 3))
			while [ $SECONDS -lt $end ]; do
				env $(san_env "$tag-ausearch") "$p/sbin/ausearch" --checkpoint "$WORK/$tag.ckpt" \
					-if "$d/log" -k storm --raw 2>> "$WORK/log/$tag-ausearch.err" |
					awk -F'[:)]' '/^type=SYSCALL/ { print $2 }' >> "$WORK/log/$tag-seen"
				case ${PIPESTATUS[0]} in 0 | 1 | 10 | 11 | 12) ;; *) fails=$((fails + 1)) ;; esac
				runs=$((runs + 1))
				sleep "${CKI:-0.3}"
			done
			wait
			"$actl" -e 0 > /dev/null
			sleep 2
			env $(san_env "$tag-ausearch") "$p/sbin/ausearch" --checkpoint "$WORK/$tag.ckpt" \
				-if "$d/log" -k storm --raw 2>> "$WORK/log/$tag-ausearch.err" |
				awk -F'[:)]' '/^type=SYSCALL/ { print $2 }' >> "$WORK/log/$tag-seen"
			stop_auditd
			total=$(cat "$WORK/log/$tag-storm"*.out | awk '{ s += $1 } END { print s }')
			logged=$(cat "$d"/log/audit.log* 2>/dev/null | grep -c '^type=SYSCALL.*key="storm"')
			seen=$(wc -l < "$WORK/log/$tag-seen")
			uniq=$(sort -u "$WORK/log/$tag-seen" | wc -l)
			T_WALL=${DUR:-5} T_USER=- T_SYS=- T_RSS=0 T_EXIT=$AUDITD_EXIT
			T_ERR=$(wc -l < "$WORK/log/$tag-ausearch.err")
			T_SAN=$(san_count "$tag-ausearch")
			row ckpt "$np" "$b" "ausearch x$runs" "opens $total, in logs $logged ($(ls "$d/log" | wc -l) files), read $seen, unique $uniq, duplicates $((seen - uniq)), missed $((logged - uniq)), ausearch failures $fails"
			rm -rf "$d/log"
			audit_reset "$actl"
		done
	done
}

case $test in
ckpt) ckpt_test "$@" ;;
rules-*) rules_test "${test#rules-}" "$@" ;;
augenrules) augenrules_test "$@" ;;
longline) longline_test ;;
auditd) auditd_test "$@" ;;
audisp-*) exec bash "$S/daemon-audisp.sh" "$test" "$@" ;;
*)
	echo "unknown test $test" >&2
	exit 1
	;;
esac
