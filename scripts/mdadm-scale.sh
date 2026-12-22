#!/bin/bash
# mdadm at scale on loop devices. Run as root.
#   mdadm-scale.sh <scenario> <outdir>
# env:
#   MD      mdadm under test (default /usr/sbin/mdadm; mdmon next to it)
#   REF_MD  optional second mdadm (Ubuntu's); read-only commands are run with
#           both and their normalized output is diffed
#   N       number of arrays / containers (many, udev, imsm, ddf, names)
#   M       member counts for "members", space separated
#   TMO     seconds per command
# Every command goes to <outdir>/cmds.tsv (seq, rc, seconds, new sanitizer
# report files, command); stdout/stderr in <outdir>/o/<seq>.{out,err}.
# rc >= 124 (timeout, signal) and new sanitizer reports go to <outdir>/alerts.

set -u
scen=$1
out=$2
MD=${MD:-/usr/sbin/mdadm}
REF=${REF_MD:-}
N=${N:-100}
M=${M:-"27 28 64 256 512"}
TMO=${TMO:-300}
IMG=${IMG:-/mnt/mdimg}
SAN=/tmp/asan
export MDADM_NO_SYSTEMCTL=1

mkdir -p "$out/o" "$IMG" "$SAN"
: > "$out/cmds.tsv"
: > "$out/alerts"
: > "$out/diffs"
: > "$out/notes"
seq=0
LOOPS=()

nsan() { find "$SAN" -type f | wc -l; }

# run <cmd...>: logged, timed, bounded
run() {
	seq=$((seq + 1))
	local b a t0 t1 rc
	b=$(nsan)
	t0=$(date +%s.%N)
	timeout -k 10 "$TMO" "$@" > "$out/o/$seq.out" 2> "$out/o/$seq.err" < /dev/null
	rc=$?
	t1=$(date +%s.%N)
	a=$(nsan)
	printf '%d\t%d\t%.2f\t%d\t%s\n' "$seq" "$rc" "$(echo "$t1 - $t0" | bc)" "$((a - b))" "$*" >> "$out/cmds.tsv"
	if [ "$rc" -ge 124 ]; then
		echo "rc=$rc [$seq] $*" >> "$out/alerts"
		head -c 2000 "$out/o/$seq.err" >> "$out/alerts"
	fi
	[ "$a" -gt "$b" ] && echo "sanitizer +$((a - b)) [$seq] $*" >> "$out/alerts"
	return $rc
}
last_out() { cat "$out/o/$seq.out"; }
last_err() { cat "$out/o/$seq.err"; }
note() { echo "$*" | tee -a "$out/notes"; }

norm() {
	sed -E -e '/Update Time|Events|Resync Status|Rebuild Status|Reshape Status|Check Status|Recovery|resync|recover|Array State|State :|^ *State|Checksum|Consistency Policy|Device Role|Bad Block Log/d' \
		-e 's/mdadm - v[^ ]*.*//' -e 's/[[:space:]]+$//' "$1"
}

# same <args...>: run MD and REF with the same arguments, diff normalized output
same() {
	run "$MD" "$@"
	local rh=$? h=$seq
	[ -n "$REF" ] || return $rh
	run "$REF" "$@"
	local rr=$? r=$seq
	if [ "$rh" != "$rr" ] || ! cmp -s <(norm "$out/o/$h.out") <(norm "$out/o/$r.out"); then
		{
			echo "=== [$h vs ref $r] rc $rh vs $rr: $*"
			diff -u <(norm "$out/o/$r.out") <(norm "$out/o/$h.out") | sed -n '3,40p'
			diff -u "$out/o/$r.err" "$out/o/$h.err" | sed -n '3,12p'
		} >> "$out/diffs"
	fi
	return $rh
}

# mkloop <name> <MiB>: new loop device in LOOP, also appended to LOOPS.
# Not to be called in $(...): LOOPS must be updated in this shell.
mkloop() {
	rm -f "$IMG/$1.img"
	truncate -s "${2}M" "$IMG/$1.img"
	LOOP=$(losetup -f --show "$IMG/$1.img") || return 1
	LOOPS+=("$LOOP")
}

wait_idle() {
	local k
	for ((k = 0; k < 150; k++)); do
		grep -qE 'resync|recovery|reshape|check' /proc/mdstat || return 0
		sleep 2
	done
}

mdstat_count() { grep -c '^md' /proc/mdstat; }
active_count() { grep -E '^md[^ ]* : active' /proc/mdstat | wc -l; }

cleanup() {
	"$MD" --stop --scan > /dev/null 2>&1
	sleep 1
	"$MD" --stop --scan > /dev/null 2>&1
	for d in "${LOOPS[@]}"; do
		"$MD" --zero-superblock "$d" > /dev/null 2>&1
		losetup -d "$d" 2> /dev/null
	done
	LOOPS=()
	rm -f "$IMG"/*.img
	rm -f /run/mdadm/map
}

# read-only views of everything that exists right now
views() {
	same --detail --scan
	same --detail --scan --verbose
	same --examine --scan
	same --examine --scan --verbose
	local md
	for md in /dev/md[0-9]* /dev/md/*; do
		[ -b "$md" ] || continue
		same --detail "$md"
		same --detail --export "$md"
		same --query "$md"
	done
	local d
	for d in "${LOOPS[@]}"; do
		same --examine "$d"
	done
	run "$MD" --examine --brief "${LOOPS[@]}"
}

levels=(0 1 4 5 6 10 linear)
metas=(0.90 1.0 1.1 1.2)
mindisks() { case $1 in 0|1|10|linear) echo 2 ;; 4|5) echo 3 ;; 6) echo 4 ;; esac; }

# create N mixed arrays; prints the md devices created to $out/arrays
create_mixed() {
	local i lvl meta k devs j d name extra
	: > "$out/arrays"
	for ((i = 0; i < N; i++)); do
		lvl=${levels[$((i % 7))]}
		meta=${metas[$(((i / 7) % 4))]}
		k=$(( $(mindisks "$lvl") + (i % 3) ))
		devs=()
		for ((j = 0; j < k; j++)); do
			mkloop "a${i}d$j" 32 && d=$LOOP || { note "losetup failed at array $i"; return 1; }
			devs+=("$d")
		done
		if ((i % 2)); then name=/dev/md/arr$i; else name=/dev/md$((i + 200)); fi
		extra=()
		((i % 3)) && extra+=(--assume-clean)
		[ "$lvl" = 1 ] && ((i % 5 == 1)) && extra+=(--bitmap=internal)
		if run "$MD" --create "$name" --run --level="$lvl" --raid-devices="$k" --metadata="$meta" "${extra[@]}" "${devs[@]}"; then
			echo "$name $lvl $meta ${devs[*]}" >> "$out/arrays"
		else
			note "create failed: $name level=$lvl meta=$meta k=$k: $(last_err | tail -2)"
		fi
	done
	udevadm settle
	note "created $(wc -l < "$out/arrays") of $N arrays; mdstat has $(mdstat_count)"
}

scen_many() {
	echo 1000 > /proc/sys/dev/raid/speed_limit_max
	create_mixed
	views
	same --detail --scan > /dev/null
	"$MD" --detail --scan > "$out/conf.detail"
	"$MD" --examine --scan > "$out/conf.examine"
	{ echo "DEVICE /dev/loop*"; cat "$out/conf.examine"; } > "$out/mdadm.conf"
	printf '#!/bin/sh\necho "$@" >> %s/monitor-events\n' "$out" > "$out/prog.sh"
	chmod +x "$out/prog.sh"
	run "$MD" --monitor --scan --oneshot --test --program="$out/prog.sh" -c "$out/mdadm.conf"
	note "monitor --oneshot --test events: $(wc -l < "$out/monitor-events" 2> /dev/null || echo 0)"

	# let the initial resyncs finish, as an admin would before maintenance
	echo 200000 > /proc/sys/dev/raid/speed_limit_max
	wait_idle
	note "before manage: mdstat busy=$(grep -cE 'resync|recovery|reshape' /proc/mdstat)"

	# manage: fail / remove / add back one member of every redundant array
	local name lvl meta devs
	while read -r name lvl meta devs; do
		set -- $devs
		case $lvl in 1|4|5|6|10)
			run "$MD" --manage "$name" --fail "$1" && run "$MD" --manage "$name" --remove "$1" &&
				run "$MD" --manage "$name" --add "$1"
			;;
		esac
	done < "$out/arrays"
	wait_idle
	run "$MD" --monitor --scan --oneshot --program="$out/prog.sh" -c "$out/mdadm.conf"

	# grow: raid1 +1 member, raid5 +1 member (1.x only), bitmaps
	local i=0 d n
	while read -r name lvl meta devs; do
		i=$((i + 1))
		n=$("$MD" --detail "$name" 2> /dev/null | awk '/Raid Devices :/ {print $4}')
		[ -n "$n" ] || continue
		case "$lvl:$meta" in
		1:*)
			mkloop "g$i" 40; d=$LOOP
			run "$MD" --grow "$name" --raid-devices=$((n + 1)) --add "$d"
			;;
		5:1.*)
			mkloop "g$i" 40; d=$LOOP
			run "$MD" --manage "$name" --add "$d" && run "$MD" --grow "$name" --raid-devices=$((n + 1))
			;;
		6:1.2|10:1.2)
			run "$MD" --grow "$name" --bitmap=internal && run "$MD" --grow "$name" --bitmap=none
			;;
		esac
	done < "$out/arrays"
	wait_idle
	note "after grow: mdstat busy=$(grep -cE 'resync|recovery|reshape' /proc/mdstat)"
	views

	# stop everything, assemble from config
	run "$MD" --stop --scan
	note "after -Ss: $(mdstat_count) md entries left"
	run "$MD" --stop --scan
	"$MD" --examine --scan > "$out/conf.examine2"
	{ echo "DEVICE /dev/loop*"; cat "$out/conf.examine2"; } > "$out/mdadm.conf"
	run "$MD" --assemble --scan -c "$out/mdadm.conf"
	note "assemble --scan: active $(active_count), md entries $(mdstat_count), expected $(wc -l < "$out/arrays")"
	same --detail --scan
	run "$MD" --stop --scan

	# incremental, members in random order
	local n=0
	for d in $(printf '%s\n' "${LOOPS[@]}" | shuf --random-source=<(yes)); do
		run "$MD" --incremental "$d" -c "$out/mdadm.conf"
		n=$((n + 1))
	done
	note "incremental on $n devices: active $(active_count), md entries $(mdstat_count)"
	run "$MD" --incremental --run --scan
	note "after -IRs: active $(active_count), md entries $(mdstat_count)"
	same --detail --scan
	run "$MD" --stop --scan

	# assemble --scan with no config file
	run "$MD" --assemble --scan -c partitions
	note "assemble --scan -c partitions: active $(active_count), md entries $(mdstat_count)"
	same --detail --scan
	cleanup
}

scen_members() {
	echo 200000 > /proc/sys/dev/raid/speed_limit_max
	local m meta lvl devs j d sp name extra rc
	for meta in 0.90 1.2; do
		for m in $M; do
			if [ "$meta" = 0.90 ] && [ "$m" -gt 28 ]; then continue; fi
			for lvl in 0 1 5 6 10; do
				devs=()
				for ((j = 0; j < m; j++)); do
					mkloop "m${j}" 24 && d=$LOOP || { note "losetup failed at member $j"; break; }
					devs+=("$d")
				done
				name=/dev/md/big
				extra=(--assume-clean)
				[ "$lvl" = 0 ] && extra=()
				run "$MD" --create "$name" --run --level="$lvl" --raid-devices="$m" --metadata="$meta" "${extra[@]}" "${devs[@]}"
				rc=$?
				note "create level=$lvl meta=$meta members=$m: rc=$rc $(last_err | tail -1)"
				if [ $rc = 0 ]; then
					udevadm settle
					same --detail "$name"
					same --detail --export "$name"
					same --examine "${devs[0]}"
					same --examine "${devs[$((m - 1))]}"
					same --examine --scan
					same --detail --scan --verbose
					if [ "$lvl" != 0 ]; then
						run "$MD" --manage "$name" --fail "${devs[$((m / 2))]}"
						run "$MD" --manage "$name" --remove "${devs[$((m / 2))]}"
						run "$MD" --manage "$name" --add "${devs[$((m / 2))]}"
						mkloop "spare" 24; sp=$LOOP
						run "$MD" --manage "$name" --add "$sp"
						same --detail "$name"
					fi
					run "$MD" --stop "$name"
					run "$MD" --assemble "$name" "${devs[@]}" ${sp:+"$sp"}
					note "  reassemble rc=$? $(last_err | tail -1)"
					run "$MD" --stop "$name"
				fi
				sp=
				cleanup
			done
		done
	done
}

imsm_env() { export IMSM_NO_PLATFORM=1 IMSM_DEVNAME_AS_SERIAL=1; }

scen_imsm() {
	imsm_env
	echo 200000 > /proc/sys/dev/raid/speed_limit_max
	run "$MD" --detail-platform
	local i k j d devs c lv
	: > "$out/containers"
	for ((i = 0; i < N; i++)); do
		k=$((2 + i % 5))
		devs=()
		for ((j = 0; j < k; j++)); do
			mkloop "c${i}d$j" 128 && d=$LOOP || break
			devs+=("$d")
		done
		c=/dev/md/imsm$i
		run "$MD" --create "$c" --run --metadata=imsm --raid-devices="$k" "${devs[@]}" || { note "container $i: $(last_err | tail -1)"; continue; }
		case $k in 2) lv=1 ;; 3) lv=5 ;; 4) lv=10 ;; *) lv=0 ;; esac
		run "$MD" --create "/dev/md/v${i}a" --run --level="$lv" --raid-devices="$k" --size=32M --assume-clean "$c" ||
			note "volume ${i}a level=$lv k=$k: $(last_err | tail -1)"
		run "$MD" --create "/dev/md/v${i}b" --run --level=0 --raid-devices="$k" "$c" ||
			note "volume ${i}b: $(last_err | tail -1)"
		echo "$c $k ${devs[*]}" >> "$out/containers"
	done
	udevadm settle
	note "imsm: $(wc -l < "$out/containers") containers, mdstat $(mdstat_count)"
	views
	run "$MD" --detail-platform --export
	run "$MD" --stop --scan
	note "after -Ss: $(mdstat_count) left"
	"$MD" --examine --scan > "$out/conf.examine"
	{ echo "DEVICE /dev/loop*"; cat "$out/conf.examine"; } > "$out/mdadm.conf"
	run "$MD" --assemble --scan -c "$out/mdadm.conf"
	note "assemble --scan: active $(active_count), md entries $(mdstat_count)"
	same --detail --scan
	run "$MD" --stop --scan
	for d in $(printf '%s\n' "${LOOPS[@]}" | shuf --random-source=<(yes)); do
		run "$MD" --incremental "$d"
	done
	note "incremental: active $(active_count), md entries $(mdstat_count)"
	run "$MD" --incremental --run --scan
	same --detail --scan
	# fail one member in containers with redundant volumes, let mdmon handle it
	local cname k2 devs2
	while read -r cname k2 devs2; do
		set -- $devs2
		[ "$k2" -le 4 ] || continue
		run "$MD" --manage "/dev/md/v$(basename "$cname" | sed 's/imsm//')a" --fail "$1"
	done < "$out/containers"
	sleep 5
	views
	pgrep -a mdmon | head -3 >> "$out/notes"
	note "mdmon processes: $(pgrep -c mdmon)"
	cleanup
}

scen_ddf() {
	echo 200000 > /proc/sys/dev/raid/speed_limit_max
	local i k j d devs c v
	: > "$out/containers"
	for ((i = 0; i < N; i++)); do
		k=$((4 + (i % 4) * 4))
		devs=()
		for ((j = 0; j < k; j++)); do
			mkloop "c${i}d$j" 96 && d=$LOOP || break
			devs+=("$d")
		done
		c=/dev/md/ddf$i
		run "$MD" --create "$c" --run --metadata=ddf --raid-devices="$k" "${devs[@]}" || { note "container $i: $(last_err | tail -1)"; continue; }
		for v in 0 1 2 3; do
			case $v in 0) l=1; r=2 ;; 1) l=5; r=3 ;; 2) l=6; r=4 ;; 3) l=0; r=$k ;; esac
			run "$MD" --create "/dev/md/d${i}v$v" --run --level=$l --raid-devices=$r --size=4M --assume-clean "$c" ||
				note "ddf $i vol $v level=$l: $(last_err | tail -1)"
		done
		echo "$c $k ${devs[*]}" >> "$out/containers"
	done
	udevadm settle
	note "ddf: $(wc -l < "$out/containers") containers, mdstat $(mdstat_count)"
	views
	run "$MD" --stop --scan
	note "after -Ss: $(mdstat_count) left"
	"$MD" --examine --scan > "$out/conf.examine"
	{ echo "DEVICE /dev/loop*"; cat "$out/conf.examine"; } > "$out/mdadm.conf"
	run "$MD" --assemble --scan -c "$out/mdadm.conf"
	note "assemble --scan: active $(active_count), md entries $(mdstat_count)"
	same --detail --scan
	run "$MD" --stop --scan
	for d in $(printf '%s\n' "${LOOPS[@]}" | shuf --random-source=<(yes)); do
		run "$MD" --incremental "$d"
	done
	note "incremental: active $(active_count), md entries $(mdstat_count)"
	run "$MD" --incremental --run --scan
	same --detail --scan
	views
	cleanup
}

# udev-driven assembly: N arrays, stop, detach all loops, re-attach them all
# at once so udev runs many "mdadm --incremental" in parallel (like a boot)
scen_udev() {
	create_mixed
	run "$MD" --stop --scan
	run "$MD" --stop --scan
	local expect
	expect=$(wc -l < "$out/arrays")
	for d in "${LOOPS[@]}"; do losetup -d "$d"; done
	LOOPS=()
	udevadm settle
	cp "$IMG"/*.img /dev/null 2> /dev/null
	local t0 t1 f
	t0=$(date +%s)
	for f in "$IMG"/*.img; do
		LOOPS+=("$(losetup -f --show "$f")")
	done
	udevadm settle -t 600
	t1=$(date +%s)
	note "udev re-attach of ${#LOOPS[@]} loops: settled in $((t1 - t0)) s; active $(active_count), md entries $(mdstat_count), expected $expect"
	# 64-md-raid-assembly.rules only acts on "add" of bare disks, and a loop
	# device gets its backing file in a "change"; replay "add" like coldplug
	run "$MD" --stop --scan
	t0=$(date +%s)
	udevadm trigger --action=add --subsystem-match=block --sysname-match='loop*'
	udevadm settle -t 600
	t1=$(date +%s)
	note "udevadm trigger --action=add: settled in $((t1 - t0)) s; active $(active_count), md entries $(mdstat_count), expected $expect"
	cat /proc/mdstat > "$out/mdstat-after-udev"
	journalctl -b --no-pager -o cat -t mdadm -t systemd-udevd 2> /dev/null | tail -200 > "$out/udev-journal"
	run "$MD" --incremental --run --scan
	note "after -IRs: active $(active_count), md entries $(mdstat_count)"
	same --detail --scan
	cleanup
}

# mdadm.conf parsing: big and odd config files against a few real arrays
scen_conf() {
	local i d devs=()
	for i in 0 1 2 3; do mkloop "cf$i" 40; devs+=("$LOOP"); done
	run "$MD" --create /dev/md/cfa --run --level=1 --raid-devices=2 --metadata=1.2 "${devs[0]}" "${devs[1]}"
	run "$MD" --create /dev/md/cfb --run --level=1 --raid-devices=2 --metadata=0.90 "${devs[2]}" "${devs[3]}"
	udevadm settle
	"$MD" --detail --scan > "$out/real-arrays"
	run "$MD" --stop --scan
	local c=$out/confs
	mkdir -p "$c"

	# many ARRAY lines
	for n in 1000 10000 50000; do
		{
			echo "DEVICE /dev/loop*"
			for ((i = 0; i < n; i++)); do
				printf 'ARRAY /dev/md/x%d metadata=1.2 UUID=%08x:%08x:%08x:%08x name=h:x%d\n' "$i" "$i" "$i" "$i" "$i" "$i"
			done
			cat "$out/real-arrays"
		} > "$c/many$n.conf"
	done
	# one very long line, continuation lines, many DEVICE globs
	{
		printf 'DEVICE'
		for ((i = 0; i < 20000; i++)); do printf ' /dev/loop%d' "$i"; done
		echo
		printf 'ARRAY /dev/md/long devices='
		for ((i = 0; i < 20000; i++)); do printf '/dev/loop%d,' "$i"; done
		echo ' UUID=01234567:89abcdef:01234567:89abcdef'
		echo 'ARRAY /dev/md/cont'
		for ((i = 0; i < 500; i++)); do echo "   name=h:cont$i"; done
		cat "$out/real-arrays"
	} > "$c/long.conf"
	# odd names and keywords
	{
		echo 'DEVICE partitions containers /dev/loop*'
		echo 'HOMEHOST <ignore>'
		echo 'AUTO +1.x +imsm -all'
		echo 'CREATE owner=root group=disk mode=0660 auto=yes names=yes'
		echo 'MAILADDR root@localhost'
		echo 'MAILFROM mdadm <mdadm@localhost>'
		echo 'PROGRAM /bin/true'
		echo 'POLICY domain=a path=pci-* action=spare'
		echo 'POLICY domain=a metadata=imsm path=* action=spare-same-slot'
		echo 'PART-POLICY type=gpt path=* auto=yes'
		echo 'SYSFS name=/dev/md/cfa sync_speed_max=1000'
		echo 'ARRAY /dev/md/"quoted name" UUID=00000000:00000000:00000000:00000001'
		echo "ARRAY /dev/md/it's UUID=00000000:00000000:00000000:00000002"
		echo 'ARRAY /dev/md/ünïcødé UUID=00000000:00000000:00000000:00000003'
		echo 'ARRAY /dev/md/a\ b UUID=00000000:00000000:00000000:00000004'
		echo 'ARRAY /dev/md/a/b/c UUID=00000000:00000000:00000000:00000005'
		echo 'ARRAY /dev/md/0123456789012345678901234567890123456789 UUID=00000000:00000000:00000000:00000006'
		echo 'ARRAY <ignore> UUID=00000000:00000000:00000000:00000007'
		echo 'ARRAY /dev/md127 UUID=zz'
		echo 'ARRAY /dev/md/x super-minor=999999999999 level=raid99 num-devices=-1 spares=99999999999'
		echo 'ARRAY /dev/md/y container=/dev/md/none member=99 UUID=00000000:00000000:00000000:00000008'
		echo 'ARRAY /dev/md/z bitmap=/nonexistent/' "$(printf 'x%.0s' {1..5000})"
		echo '"ARRAY"'
		echo 'ARRAY'
		echo 'ARRAY "'
		echo "ARRAY '"
		printf 'ARRAY /dev/md/t\ttab=1\n'
		printf 'ARR\0AY /dev/md/nul\n'
		printf 'ARRAY /dev/md/noeol UUID=00000000:00000000:00000000:00000009'
		echo
		cat "$out/real-arrays"
	} > "$c/odd.conf"
	# conf.d directory with many files
	mkdir -p "$c/conf.d"
	for ((i = 0; i < 2000; i++)); do
		printf 'ARRAY /dev/md/d%d UUID=%08x:0:0:0\n' "$i" "$i" > "$c/conf.d/$i.conf"
	done
	cat "$out/real-arrays" > "$c/conf.d/zzz.conf"

	local f
	for f in "$c"/many1000.conf "$c"/many10000.conf "$c"/many50000.conf "$c"/long.conf "$c"/odd.conf "$c/conf.d"; do
		same --examine --scan -c "$f"
		same --detail --scan -c "$f"
		run "$MD" --assemble --scan -c "$f"
		note "$(basename "$f"): assemble rc=$? active $(active_count); $(last_err | head -3 | tr '\n' '|')"
		same --detail --scan -c "$f"
		run "$MD" --monitor --scan --oneshot --program=/bin/true -c "$f"
		run "$MD" --stop --scan -c "$f"
		for d in "${devs[@]}"; do run "$MD" --incremental "$d" -c "$f"; done
		run "$MD" --incremental --run --scan -c "$f"
		note "$(basename "$f"): incremental active $(active_count)"
		run "$MD" --stop --scan -c "$f"
	done
	cleanup
}

# array names: lengths and characters, through create / detail / assemble
scen_names() {
	local names=() i
	for i in 1 15 16 31 32 33 40 64; do names+=("$(printf 'n%.0s' $(seq 1 "$i"))"); done
	names+=(0 1 127 128 999999 md0 md_d0 "has space" "a/b" "../x" ".hidden" "-dash" "ünï" 'q"q' "q'q" 'b\s' 'st*r' 'ques?' '[br]' '$var' 'semi;colon' 'x:y' 'h:name')
	local meta n d1 d2 k=0
	for meta in 1.2 0.90 1.0; do
		for n in "${names[@]}"; do
			k=$((k + 1))
			mkloop "n${k}a" 24; d1=$LOOP
			mkloop "n${k}b" 24; d2=$LOOP
			run "$MD" --create "/dev/md/$n" --run --level=1 --raid-devices=2 --metadata="$meta" "$d1" "$d2"
			note "create meta=$meta name=[$n] rc=$? $(last_err | tail -1)"
			[ "$meta" = 0.90 ] && continue
			mkloop "n${k}c" 24; d1=$LOOP
			mkloop "n${k}d" 24; d2=$LOOP
			run "$MD" --create "/dev/md/x$k" --name="$n" --run --level=1 --raid-devices=2 --metadata="$meta" "$d1" "$d2"
			note "create meta=$meta --name=[$n] rc=$? $(last_err | tail -1)"
		done
	done
	udevadm settle
	views
	ls -la /dev/md > "$out/dev-md"
	run "$MD" --stop --scan
	"$MD" --examine --scan > "$out/conf.examine"
	{ echo "DEVICE /dev/loop*"; cat "$out/conf.examine"; } > "$out/mdadm.conf"
	run "$MD" --assemble --scan -c "$out/mdadm.conf"
	note "assemble --scan: active $(active_count) md entries $(mdstat_count)"
	same --detail --scan
	ls -la /dev/md > "$out/dev-md-2"
	cleanup
}

case $scen in
many | members | imsm | ddf | udev | conf | names) "scen_$scen" ;;
*) echo "unknown scenario $scen" >&2; exit 2 ;;
esac

{
	echo "commands: $(wc -l < "$out/cmds.tsv")"
	echo "rc>=124: $(awk -F'\t' '$2 >= 124' "$out/cmds.tsv" | wc -l)"
	echo "commands followed by new sanitizer reports: $(awk -F'\t' '$4 > 0' "$out/cmds.tsv" | wc -l)"
	echo "sanitizer report files: $(nsan)"
	echo "ref diffs: $(grep -c '^===' "$out/diffs")"
	echo "slowest commands:"
	sort -t$'\t' -k3,3 -rn "$out/cmds.tsv" | head -8 | awk -F'\t' '{printf "  %6.2fs rc=%d %s\n", $3, $2, substr($5, 1, 150)}'
	echo "rc counts:"
	awk -F'\t' '{print $2}' "$out/cmds.tsv" | sort | uniq -c | sort -rn | head
} > "$out/summary"
cat "$out/summary"
