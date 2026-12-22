#!/bin/bash
# nvme-cli scan on a GitHub runner: kernel nvmet (loop + tcp on 127.0.0.1)
# targets, then the built nvme (ASan+UBSan) and the distro nvme run the
# enumeration / fabrics commands against them.
#
# usage (as root): nvme-scan.sh <scenario> <nvme> <distro-nvme> <outdir>
# scenarios: topology bigns fabrics churn args
#
# Every command's output goes to <outdir>; the job prints only counts.

set -u
SC=$1
NVME=$2
DNVME=$3
OUT=$4
HERE=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$OUT/cmd" "$OUT/san" "$OUT/dcmd"
export ASAN_OPTIONS="log_path=$OUT/san/asan:detect_leaks=1:detect_stack_use_after_return=1:allocator_may_return_null=1:max_allocation_size_mb=2048"
export UBSAN_OPTIONS="log_path=$OUT/san/ubsan:print_stacktrace=1"
export NVME_SANDBOX=0
CFS=/sys/kernel/config/nvmet
IMG=/var/tmp/nvmet-img
mkdir -p "$IMG"
N=0

# run <tag> <args...>: the built nvme
run() {
	local tag=$1; shift
	N=$((N + 1))
	local f="$OUT/cmd/$(printf %05d $N)"
	printf '%s\n' "$*" > "$f.args"
	local t0 t1 rc
	t0=$(date +%s.%N)
	/usr/bin/time -f '%M' -o "$f.rss" timeout -s KILL "${TMO:-120}" "$NVME" "$@" > "$f.out" 2> "$f.err"
	rc=$?
	t1=$(date +%s.%N)
	printf '%s\t%s\t%s\t%.3f\t%s\t%s\n' "$N" "$tag" "$rc" "$(echo "$t1 - $t0" | bc)" \
		"$(tail -1 "$f.rss" 2>/dev/null)" "$*" >> "$OUT/runs.tsv"
	return $rc
}

# drun <args...>: the distro nvme, same numbering as the last run()
drun() {
	local f="$OUT/dcmd/$(printf %05d $N)"
	printf '%s\n' "$*" > "$f.args"
	timeout -s KILL "${TMO:-120}" "$DNVME" "$@" > "$f.out" 2> "$f.err"
	echo $? > "$f.rc"
}

both() {
	local tag=$1; shift
	run "$tag" "$@"
	drun "$@"
}

setup_hostnqn() {
	mkdir -p /etc/nvme
	if [ ! -s /etc/nvme/hostnqn ]; then
		local u
		u=$(cat /proc/sys/kernel/random/uuid)
		echo "nqn.2014-08.org.nvmexpress:uuid:$u" > /etc/nvme/hostnqn
		echo "$u" > /etc/nvme/hostid
	fi
}

load_modules() {
	local m
	for m in nvmet nvme-loop nvmet-tcp nvme-tcp nvme-fabrics; do
		modprobe "$m" || return 1
	done
	mountpoint -q /sys/kernel/config || mount -t configfs none /sys/kernel/config
	echo "multipath: $(cat /sys/module/nvme_core/parameters/multipath 2>/dev/null)" >> "$OUT/env.txt"
}

mkport() { # id trtype [traddr trsvcid]
	local p=$CFS/ports/$1
	mkdir -p "$p"
	echo "$2" > "$p/addr_trtype"
	if [ "$2" = tcp ]; then
		echo ipv4 > "$p/addr_adrfam"
		echo "$3" > "$p/addr_traddr"
		echo "$4" > "$p/addr_trsvcid"
	fi
}

# mksub <nqn> <nr-ns> [model] [serial] [firmware]
mksub() {
	local s=$CFS/subsystems/$1 j img
	mkdir "$s" || { echo "mksub failed: $1" >> "$OUT/env.txt"; return 1; }
	echo 1 > "$s/attr_allow_any_host"
	[ -n "${3:-}" ] && { printf '%s' "$3" > "$s/attr_model" || echo "model rejected: $3" >> "$OUT/env.txt"; }
	[ -n "${4:-}" ] && { printf '%s' "$4" > "$s/attr_serial" || echo "serial rejected: $4" >> "$OUT/env.txt"; }
	[ -n "${5:-}" ] && { printf '%s' "$5" > "$s/attr_firmware" 2>/dev/null || echo "firmware rejected: $5" >> "$OUT/env.txt"; }
	for ((j = 1; j <= $2; j++)); do
		mkns "$1" "$j"
	done
}

mkns() { # nqn nsid
	local s=$CFS/subsystems/$1 img
	img=$IMG/$(echo "$1" | md5sum | cut -c1-12)-$2
	truncate -s 16M "$img"
	mkdir "$s/namespaces/$2" || { echo "mkns failed: $1 $2" >> "$OUT/env.txt"; return 1; }
	echo "$img" > "$s/namespaces/$2/device_path"
	echo 1 > "$s/namespaces/$2/buffered_io" 2>/dev/null
	echo 1 > "$s/namespaces/$2/enable" || echo "enable failed: $1 $2" >> "$OUT/env.txt"
}

link() { ln -s "$CFS/subsystems/$1" "$CFS/ports/$2/subsystems/$1"; }

settle() { udevadm settle -t 30 2>/dev/null; sleep "${1:-1}"; }

ctrls() { ls /sys/class/nvme/ 2>/dev/null | grep -E '^nvme[0-9]+$' | sort -V; }
nsdevs() { ls /dev/ 2>/dev/null | grep -E '^nvme[0-9]+n[0-9]+$' | sort -V; }

enum_cmds() {
	local p=$1 fmt
	for fmt in normal json; do
		both "$p list $fmt" list -o $fmt
		both "$p list -v $fmt" list -v -o $fmt
		both "$p list-subsys $fmt" list-subsys -o $fmt
		both "$p list-subsys -v $fmt" list-subsys -v -o $fmt
		both "$p show-topology $fmt" show-topology -o $fmt
		both "$p show-topology ctrl $fmt" show-topology -r ctrl -o $fmt
		both "$p show-topology multipath $fmt" show-topology -r multipath -o $fmt
		both "$p show-topology -v $fmt" show-topology -v -o $fmt
	done
	both "$p show-topology tabular" show-topology -o tabular
	both "$p show-topology ctrl tabular" show-topology -r ctrl -o tabular
	local d
	d=$(nsdevs | head -1)
	if [ -n "$d" ]; then
		both "$p list-subsys dev" list-subsys "/dev/$d" -o json
		both "$p show-topology dev" show-topology "/dev/$d" -o json
	fi
}

per_ctrl_cmds() {
	local c=$1 fmt
	for fmt in normal json; do
		both "ctrl id-ctrl $fmt" id-ctrl "/dev/$c" -o $fmt
		both "ctrl smart-log $fmt" smart-log "/dev/$c" -o $fmt
		both "ctrl error-log $fmt" error-log "/dev/$c" -o $fmt
		both "ctrl fw-log $fmt" fw-log "/dev/$c" -o $fmt
		both "ctrl ana-log $fmt" ana-log "/dev/$c" -o $fmt
		both "ctrl effects-log $fmt" effects-log "/dev/$c" -o $fmt
		both "ctrl supported-log-pages $fmt" supported-log-pages "/dev/$c" -o $fmt
		both "ctrl list-ns $fmt" list-ns "/dev/$c" -o $fmt
		both "ctrl list-ns all $fmt" list-ns "/dev/$c" --all -o $fmt
		both "ctrl list-ctrl $fmt" list-ctrl "/dev/$c" -o $fmt
		both "ctrl get-feature 7 $fmt" get-feature "/dev/$c" -f 7 -o $fmt
		both "ctrl show-regs $fmt" show-regs "/dev/$c" -o $fmt
		both "ctrl get-property $fmt" get-property "/dev/$c" -O 0 -o $fmt
		both "ctrl id-ns 1 $fmt" id-ns "/dev/$c" -n 1 -o $fmt
		both "ctrl ns-descs 1 $fmt" ns-descs "/dev/$c" -n 1 -o $fmt
		both "ctrl id-ns-csi $fmt" id-iocs "/dev/$c" -o $fmt
		both "ctrl endurance $fmt" endurance-event-agg-log "/dev/$c" -o $fmt
	done
}

per_ns_cmds() {
	local d=$1 fmt
	for fmt in normal json; do
		both "ns id-ns $fmt" id-ns "/dev/$d" -o $fmt
		both "ns smart-log $fmt" smart-log "/dev/$d" -o $fmt
		both "ns ns-descs $fmt" ns-descs "/dev/$d" -o $fmt
		both "ns id-ctrl $fmt" id-ctrl "/dev/$d" -o $fmt
	done
	both "ns read" read "/dev/$d" -s 0 -c 0 -z 512 -d /dev/null
	both "ns write-zeroes" write-zeroes "/dev/$d" -s 0 -c 7
	both "ns flush" flush "/dev/$d"
	both "ns get-lba-status" get-lba-status "/dev/$d" -s 0 -m 1 -a 2 -l 0
}

json_check() {
	# Count the -o json outputs which are not valid JSON (both binaries).
	python3 - "$OUT" <<'EOF' > "$OUT/json-check.txt"
import glob, json, os, sys
out = sys.argv[1]
for d in ("cmd", "dcmd"):
    for a in sorted(glob.glob(os.path.join(out, d, "*.args"))):
        args = open(a).read()
        if "-o json" not in args:
            continue
        o = a[:-5] + ".out"
        try:
            data = open(o, "rb").read()
        except OSError:
            continue
        if not data.strip():
            continue
        try:
            json.loads(data.decode("utf-8"))
        except Exception as e:
            print(f"{d}\t{os.path.basename(a)[:-5]}\t{type(e).__name__}: {e}\t{args.strip()}")
EOF
}

finish() {
	json_check
	local nrun nz tmo sig san badjson
	nrun=$(wc -l < "$OUT/runs.tsv" 2>/dev/null || echo 0)
	nz=$(awk -F'\t' '$3 != 0' "$OUT/runs.tsv" 2>/dev/null | wc -l)
	tmo=$(awk -F'\t' '$3 == 137 || $3 == 124' "$OUT/runs.tsv" 2>/dev/null | wc -l)
	sig=$(awk -F'\t' '$3 > 128 && $3 != 137' "$OUT/runs.tsv" 2>/dev/null | wc -l)
	san=$(ls "$OUT/san" | wc -l)
	badjson=$(wc -l < "$OUT/json-check.txt")
	echo "scenario=$SC runs=$nrun nonzero=$nz killed_by_timeout=$tmo signals=$sig sanitizer_files=$san bad_json=$badjson"
}

case "$SC" in
topology)
	setup_hostnqn
	load_modules || { echo "modules missing"; exit 1; }
	mkport 1 loop
	mkport 2 tcp 127.0.0.1 4420
	mkport 3 tcp 127.0.0.1 4421
	# second tcp port: ANA group 1 non-optimized
	echo non-optimized > $CFS/ports/3/ana_groups/1/ana_state 2>/dev/null
	NL=${NLOOP:-64}; NM=${NMP:-16}
	for ((i = 1; i <= NL; i++)); do
		mksub "nqn.2026-12.io.osslab:loop-$i" 4 && link "nqn.2026-12.io.osslab:loop-$i" 1
	done
	for ((i = 1; i <= NM; i++)); do
		mksub "nqn.2026-12.io.osslab:mp-$i" 2 && link "nqn.2026-12.io.osslab:mp-$i" 2 && link "nqn.2026-12.io.osslab:mp-$i" 3
	done
	for ((i = 1; i <= NL; i++)); do
		run "connect loop" connect -t loop -n "nqn.2026-12.io.osslab:loop-$i" --nr-io-queues=1
	done
	for ((i = 1; i <= NM; i++)); do
		run "connect tcp a" connect -t tcp -a 127.0.0.1 -s 4420 -n "nqn.2026-12.io.osslab:mp-$i" --nr-io-queues=1
		run "connect tcp b" connect -t tcp -a 127.0.0.1 -s 4421 -n "nqn.2026-12.io.osslab:mp-$i" --nr-io-queues=1
	done
	settle 3
	echo "ctrls=$(ctrls | wc -l) nsdevs=$(nsdevs | wc -l)" >> "$OUT/env.txt"
	enum_cmds full
	for c in $(ctrls | head -6) $(ctrls | tail -4); do per_ctrl_cmds "$c"; done
	for d in $(nsdevs | head -4) $(nsdevs | tail -4); do per_ns_cmds "$d"; done
	c=$(ctrls | head -1)
	run "ns-rescan" ns-rescan "/dev/$c"
	run "reset" reset "/dev/$c"
	settle 2
	enum_cmds after-reset
	# disable one path's port of a multipath subsystem: the path goes away
	rm -f "$CFS/ports/3/subsystems/nqn.2026-12.io.osslab:mp-1"
	echo inaccessible > $CFS/ports/3/ana_groups/1/ana_state 2>/dev/null
	settle 5
	enum_cmds degraded
	run "disconnect nqn" disconnect -n "nqn.2026-12.io.osslab:mp-2"
	run "disconnect dev" disconnect -d "$(ctrls | head -1)"
	settle 2
	enum_cmds partial
	run "disconnect-all" disconnect-all
	settle 2
	enum_cmds empty
	;;
bigns)
	setup_hostnqn
	load_modules || { echo "modules missing"; exit 1; }
	mkport 1 loop
	mksub nqn.2026-12.io.osslab:big "${NBIG:-1024}" && link nqn.2026-12.io.osslab:big 1
	# sparse NSIDs, including the largest valid one
	mksub nqn.2026-12.io.osslab:sparse 0
	for j in 1 2 255 256 65535 65536 16777215 4294967294; do mkns nqn.2026-12.io.osslab:sparse $j; done
	link nqn.2026-12.io.osslab:sparse 1
	run "connect big" connect -t loop -n nqn.2026-12.io.osslab:big --nr-io-queues=1
	run "connect sparse" connect -t loop -n nqn.2026-12.io.osslab:sparse --nr-io-queues=1
	settle 10
	echo "ctrls=$(ctrls | wc -l) nsdevs=$(nsdevs | wc -l)" >> "$OUT/env.txt"
	enum_cmds big
	for c in $(ctrls); do per_ctrl_cmds "$c"; done
	for d in $(nsdevs | head -3) $(nsdevs | tail -10); do per_ns_cmds "$d"; done
	for c in $(ctrls); do
		for j in 255 256 65535 65536 16777215 4294967294 4294967295; do
			both "id-ns nsid $j" id-ns "/dev/$c" -n $j -o json
			both "ns-descs nsid $j" ns-descs "/dev/$c" -n $j -o json
		done
	done
	run "disconnect-all" disconnect-all
	settle 2
	;;
fabrics)
	setup_hostnqn
	load_modules || { echo "modules missing"; exit 1; }
	mkport 2 tcp 127.0.0.1 4420
	mkport 3 tcp 127.0.0.1 4421
	NF=${NFAB:-200}
	for ((i = 1; i <= NF; i++)); do
		mksub "nqn.2026-12.io.osslab:fab-$i" 1 && link "nqn.2026-12.io.osslab:fab-$i" 2
	done
	# names at the limits, and characters that need escaping in JSON
	long=nqn.2026-12.io.osslab:$(printf 'x%.0s' $(seq 1 201))
	mksub "$long" 1 "M$(printf 'm%.0s' $(seq 1 39))" "S$(printf 's%.0s' $(seq 1 19))" "FFFFFFFF" && link "$long" 3
	mksub 'nqn.2026-12.io.osslab:q"uote\back' 1 'model "quoted" \ back' 'ser"al\x' 'fw"1\' && link 'nqn.2026-12.io.osslab:q"uote\back' 3
	mksub 'nqn.2026-12.io.osslab:sp ace%s%n' 1 '%s%n%x model' '%n%n%n' && link 'nqn.2026-12.io.osslab:sp ace%s%n' 3
	mksub 'nqn.2026-12.io.osslab:ctl' 1 $'tab\there' $'nl\nx' && link 'nqn.2026-12.io.osslab:ctl' 3
	mksub "nqn.2026-12.io.osslab:utf8-ä" 1 "modèle-ünï" && link "nqn.2026-12.io.osslab:utf8-ä" 3
	cat /sys/kernel/config/nvmet/subsystems/*/attr_model > "$OUT/models.txt" 2>&1
	settle 1
	for fmt in normal json; do
		both "discover $fmt" discover -t tcp -a 127.0.0.1 -s 4420 -o $fmt
		both "discover -v $fmt" discover -v -t tcp -a 127.0.0.1 -s 4420 -o $fmt
		both "discover 4421 $fmt" discover -t tcp -a 127.0.0.1 -s 4421 -o $fmt
	done
	both "discover raw" discover -t tcp -a 127.0.0.1 -s 4420 -r /dev/null
	run "connect-all 4421" connect-all -t tcp -a 127.0.0.1 -s 4421 --nr-io-queues=1
	settle 3
	echo "after connect-all 4421: ctrls=$(ctrls | wc -l)" >> "$OUT/env.txt"
	enum_cmds special
	for c in $(ctrls); do per_ctrl_cmds "$c"; done
	run "disconnect-all" disconnect-all
	settle 2
	run "connect-all 4420" connect-all -t tcp -a 127.0.0.1 -s 4420 --nr-io-queues=1
	settle 5
	echo "after connect-all 4420: ctrls=$(ctrls | wc -l)" >> "$OUT/env.txt"
	enum_cmds many
	run "connect-all again" connect-all -t tcp -a 127.0.0.1 -s 4420 --nr-io-queues=1
	settle 2
	echo "after connect-all again: ctrls=$(ctrls | wc -l)" >> "$OUT/env.txt"
	run "disconnect-all" disconnect-all
	settle 2
	# discovery.conf with many lines, then bare discover / connect-all
	{
		for ((i = 0; i < 50; i++)); do echo "-t tcp -a 127.0.0.1 -s 4420"; done
		echo "# comment"
		echo ""
		echo "-t tcp -a 127.0.0.1 -s 4421 $(printf -- '-q nqn.x %.0s' $(seq 1 30))"
		printf -- '-t tcp -a %s\n' "$(printf 'a%.0s' $(seq 1 5000))"
	} > /etc/nvme/discovery.conf
	both "discover conf" discover -o json
	run "connect-all conf" connect-all --nr-io-queues=1
	settle 3
	echo "after connect-all conf: ctrls=$(ctrls | wc -l)" >> "$OUT/env.txt"
	both "config scan dump" config --scan --dump
	run "config scan update" config --scan --update
	cp /etc/nvme/config.json "$OUT/config.json" 2>/dev/null
	run "disconnect-all" disconnect-all
	settle 2
	run "connect-all json" connect-all --nr-io-queues=1
	settle 3
	echo "after connect-all json: ctrls=$(ctrls | wc -l)" >> "$OUT/env.txt"
	enum_cmds json-config
	run "disconnect-all" disconnect-all
	settle 2
	;;
churn)
	# enumerate while controllers come and go
	setup_hostnqn
	load_modules || { echo "modules missing"; exit 1; }
	mkport 1 loop
	mkport 2 tcp 127.0.0.1 4420
	for ((i = 1; i <= 16; i++)); do
		mksub "nqn.2026-12.io.osslab:ch-$i" 2 && link "nqn.2026-12.io.osslab:ch-$i" 1 && link "nqn.2026-12.io.osslab:ch-$i" 2
	done
	DUR=${CHURN_SECS:-240}
	(
		end=$((SECONDS + DUR))
		while [ $SECONDS -lt $end ]; do
			for ((i = 1; i <= 16; i++)); do
				"$DNVME" connect -t loop -n "nqn.2026-12.io.osslab:ch-$i" --nr-io-queues=1 >/dev/null 2>&1
				"$DNVME" connect -t tcp -a 127.0.0.1 -s 4420 -n "nqn.2026-12.io.osslab:ch-$i" --nr-io-queues=1 >/dev/null 2>&1
			done
			for ((i = 1; i <= 16; i++)); do
				"$DNVME" disconnect -n "nqn.2026-12.io.osslab:ch-$i" >/dev/null 2>&1
			done
		done
	) &
	cp=$!
	end=$((SECONDS + DUR))
	TMO=60
	while [ $SECONDS -lt $end ]; do
		run "churn list json" list -o json
		run "churn list-subsys json" list-subsys -o json
		run "churn show-topology" show-topology -o json
		run "churn show-topology mp" show-topology -r multipath
		run "churn list -v" list -v
	done
	wait $cp
	run "disconnect-all" disconnect-all
	;;
misc)
	# the same subsystems seen by two host NQNs; namespaces that come and go
	setup_hostnqn
	load_modules || { echo "modules missing"; exit 1; }
	mkport 1 loop
	mkport 2 tcp 127.0.0.1 4420
	u2=$(cat /proc/sys/kernel/random/uuid)
	H2=nqn.2014-08.org.nvmexpress:uuid:$u2
	for ((i = 1; i <= 4; i++)); do
		mksub "nqn.2026-12.io.osslab:mh-$i" 3 && link "nqn.2026-12.io.osslab:mh-$i" 1 && link "nqn.2026-12.io.osslab:mh-$i" 2
	done
	for ((i = 1; i <= 4; i++)); do
		run "connect host1" connect -t loop -n "nqn.2026-12.io.osslab:mh-$i" --nr-io-queues=1
		run "connect host2" connect -t tcp -a 127.0.0.1 -s 4420 -n "nqn.2026-12.io.osslab:mh-$i" --hostnqn="$H2" --hostid="$u2" --nr-io-queues=1
	done
	settle 3
	echo "multihost: ctrls=$(ctrls | wc -l) nsdevs=$(nsdevs | wc -l)" >> "$OUT/env.txt"
	ls -l /sys/class/nvme-subsystem/ >> "$OUT/env.txt" 2>&1
	enum_cmds multihost
	for c in $(ctrls | head -2); do per_ctrl_cmds "$c"; done
	# disable a namespace, add one, grow one
	echo 0 > "$CFS/subsystems/nqn.2026-12.io.osslab:mh-1/namespaces/2/enable"
	mkns "nqn.2026-12.io.osslab:mh-1" 9
	img=$IMG/$(echo "nqn.2026-12.io.osslab:mh-2" | md5sum | cut -c1-12)-1
	truncate -s 64M "$img"
	echo 1 > "$CFS/subsystems/nqn.2026-12.io.osslab:mh-2/namespaces/1/revalidate_size" 2>/dev/null
	settle 5
	echo "after ns changes: nsdevs=$(nsdevs | wc -l)" >> "$OUT/env.txt"
	enum_cmds ns-changed
	run "disconnect host2" disconnect -n "nqn.2026-12.io.osslab:mh-3"
	settle 2
	enum_cmds partial
	run "disconnect-all" disconnect-all
	settle 2
	;;
args)
	setup_hostnqn
	load_modules || { echo "modules missing"; exit 1; }
	mkport 1 loop
	mksub nqn.2026-12.io.osslab:args 4 && link nqn.2026-12.io.osslab:args 1
	"$DNVME" connect -t loop -n nqn.2026-12.io.osslab:args --nr-io-queues=1
	settle 3
	"$NVME" utils dump-command-metadata > "$OUT/metadata.json" 2> "$OUT/metadata.err"
	export NVME DNVME OUT
	python3 "$HERE/nvme-args.py" "$OUT/metadata.json" "${SHARD:-0}" "${SHARDS:-1}"
	;;
*)
	echo "unknown scenario $SC"; exit 1 ;;
esac

finish
