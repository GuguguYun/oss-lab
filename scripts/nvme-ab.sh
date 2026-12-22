#!/bin/bash
# A/B of nvme builds against kernel nvmet targets: a loop subsystem, the
# same loop subsystem connected twice (-D), and a tcp subsystem with two
# paths (ports 4420 and 4421 on 127.0.0.1).
#
# usage (as root): nvme-ab.sh <iterations> <name>=<nvme> ...
# Prints a markdown table.

set -u
ITER=$1; shift
CFS=/sys/kernel/config/nvmet
IMG=/var/tmp/nvmet-ab
OUT=/tmp/nvme-ab
mkdir -p "$IMG" "$OUT"
export NVME_SANDBOX=0

mkdir -p /etc/nvme
if [ ! -s /etc/nvme/hostnqn ]; then
	u=$(cat /proc/sys/kernel/random/uuid)
	echo "nqn.2014-08.org.nvmexpress:uuid:$u" > /etc/nvme/hostnqn
	echo "$u" > /etc/nvme/hostid
fi
for m in nvmet nvme-loop nvmet-tcp nvme-tcp nvme-fabrics; do modprobe "$m"; done
mountpoint -q /sys/kernel/config || mount -t configfs none /sys/kernel/config

mksub() { # nqn nr-ns
	local s=$CFS/subsystems/$1 j
	mkdir "$s"
	echo 1 > "$s/attr_allow_any_host"
	for ((j = 1; j <= $2; j++)); do
		truncate -s 16M "$IMG/$1-$j"
		mkdir "$s/namespaces/$j"
		echo "$IMG/$1-$j" > "$s/namespaces/$j/device_path"
		echo 1 > "$s/namespaces/$j/enable"
	done
}
mkport() { # id trtype [trsvcid]
	local p=$CFS/ports/$1
	mkdir "$p"
	echo "$2" > "$p/addr_trtype"
	if [ "$2" = tcp ]; then
		echo ipv4 > "$p/addr_adrfam"
		echo 127.0.0.1 > "$p/addr_traddr"
		echo "$3" > "$p/addr_trsvcid"
	fi
}
link() { ln -s "$CFS/subsystems/$1" "$CFS/ports/$2/subsystems/$1"; }

mkport 1 loop
mkport 2 tcp 4420
mkport 3 tcp 4421
mksub ab-loop 2 && link ab-loop 1
mksub ab-tcp 2 && link ab-tcp 2 && link ab-tcp 3

first=${1#*=}
"$first" connect -t loop -n ab-loop --nr-io-queues=1 > /dev/null
"$first" connect -t loop -n ab-loop --nr-io-queues=1 -D > /dev/null
"$first" connect -t tcp -a 127.0.0.1 -s 4420 -n ab-tcp --nr-io-queues=1 > /dev/null
"$first" connect -t tcp -a 127.0.0.1 -s 4421 -n ab-tcp --nr-io-queues=1 > /dev/null
udevadm settle -t 30
sleep 2
loopctrl=
for c in /sys/class/nvme/nvme*; do
	[ "$(cat "$c/transport")" = loop ] && { loopctrl=/dev/$(basename "$c"); break; }
done
echo "controllers:"
for c in /sys/class/nvme/nvme*; do
	echo "  $(basename "$c") $(cat "$c/transport") [$(cat "$c/address" 2>/dev/null)]"
done
echo "loop controller for lat-log: $loopctrl"

CMDS=(
	"show-topology -o tabular"
	"show-topology -r ctrl -o tabular"
	"show-topology"
	"show-topology -r ctrl"
	"show-topology -r multipath"
	"list -v"
	"list-subsys"
	"list-subsys -v"
	"memblaze lat-log $loopctrl"
	"memblaze lat-log $loopctrl --param 0,0"
	"memblaze lat-log $loopctrl --param 1,100"
)

echo
echo "| command | build | runs | exit codes | crashes | sanitizer reports | lines with (null) | list-subsys tcp lines |"
echo "|---|---|---|---|---|---|---|---|"
for cmd in "${CMDS[@]}"; do
	for nb in "$@"; do
		name=${nb%%=*}
		bin=${nb#*=}
		rcs="" crash=0 san=0 nulls=0 tcp=""
		for ((i = 0; i < ITER; i++)); do
			d=$OUT/$name-$i
			rm -rf "$d"; mkdir -p "$d"
			# shellcheck disable=SC2086
			ASAN_OPTIONS="log_path=$d/asan:detect_leaks=1" \
			UBSAN_OPTIONS="log_path=$d/ubsan:print_stacktrace=1" \
				timeout 60 "$bin" $cmd > "$d/out" 2> "$d/err"
			rc=$?
			rcs="$rcs $rc"
			[ $rc -ge 128 ] && crash=$((crash + 1))
			if grep -qs -E 'ERROR: AddressSanitizer|runtime error' "$d"/asan* "$d"/ubsan* 2>/dev/null; then
				san=$((san + 1))
				[ -z "$(ls "$OUT"/first-"$name"-"${cmd// /_}" 2>/dev/null)" ] &&
					cat "$d"/asan* "$d"/ubsan* 2>/dev/null | grep -E 'ERROR|runtime error|^    #[0-6] ' | head -8 > "$OUT/first-$name-${cmd// /_}"
			fi
			nulls=$((nulls + $(grep -c '(null)' "$d/out")))
			[ $i = 0 ] && tcp=$(grep -E '^ \+- nvme[0-9]+ tcp' "$d/out" | sed 's/^ +- //' | tr '\n' ';')
		done
		echo "| \`$cmd\` | $name | $ITER |$rcs | $crash | $san | $nulls | ${tcp:-} |"
	done
done
echo
echo "first sanitizer report per build and command:"
for f in "$OUT"/first-*; do
	[ -s "$f" ] || continue
	echo "--- $(basename "$f")"
	cat "$f"
done
"$first" disconnect-all > /dev/null
