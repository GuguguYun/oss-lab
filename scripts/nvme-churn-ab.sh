#!/bin/bash
# Same-runner A/B of nvme builds while controllers come and go. Churn
# workers connect and disconnect nvme-loop and nvme-tcp controllers of
# kernel nvmet subsystems; lanes run the list commands of every build in
# turn, so all builds see the same churn.
#
# usage (as root): nvme-churn-ab.sh <seconds> <lanes> <workers> <churn nvme> <name>=<nvme> ...
# <nvme> is <src>/<builddir>/nvme, the source is used to tell which
# argument of a table row was NULL. Prints a markdown summary.

set -u
DUR=$1 LANES=$2 WORKERS=$3 CNVME=$4
shift 4
BUILDS=("$@")
CFS=/sys/kernel/config/nvmet
IMG=/var/tmp/nvmet-churn
OUT=/tmp/nvme-churn
NSUB=16
mkdir -p "$IMG" "$OUT/first"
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
for ((i = 1; i <= NSUB; i++)); do
	mksub "nqn.2026-12.io.osslab:churn-$i" 2
	link "nqn.2026-12.io.osslab:churn-$i" 1
	link "nqn.2026-12.io.osslab:churn-$i" 2
done

# worker <w> <end>: connects its subsystems over loop and tcp, then
# disconnects them, until <end>
worker() {
	local w=$1 end=$2 i n=0
	while [ $SECONDS -lt "$end" ]; do
		for ((i = w; i <= NSUB; i += WORKERS)); do
			"$CNVME" connect -t loop -n "nqn.2026-12.io.osslab:churn-$i" --nr-io-queues=1 > /dev/null 2>&1
			"$CNVME" connect -t tcp -a 127.0.0.1 -s 4420 -n "nqn.2026-12.io.osslab:churn-$i" --nr-io-queues=1 > /dev/null 2>&1
		done
		for ((i = w; i <= NSUB; i += WORKERS)); do
			"$CNVME" disconnect -n "nqn.2026-12.io.osslab:churn-$i" > /dev/null 2>&1
		done
		n=$((n + 1))
	done
	echo "$n" > "$OUT/worker-$w"
}

# kind <dir> <src>: what the sanitizer reports in <dir> are about
kind() {
	local d=$1 src=$2 r line
	r=$(cat "$d"/asan* "$d"/ubsan* 2>/dev/null)
	if grep -q 'ERROR: AddressSanitizer' <<< "$r"; then
		if grep -q 'nvme_resources_init' <<< "$r"; then
			echo name-hash
		elif grep -q '_add_row' <<< "$r"; then
			# the argument of the row which was NULL
			line=$(grep -m1 -oE 'cmds-list-print-stdout\.c:[0-9]+' <<< "$r" | cut -d: -f2)
			[ -n "$line" ] &&
				line=$(sed -n "${line}p" "$src/plugins/cmds-list/cmds-list-print-stdout.c")
			case $line in
			*state*) echo table-state ;;
			*ctrl,* | *ctrl\)*) echo table-name ;;
			*) echo table-other ;;
			esac
		else
			echo asan-other
		fi
	elif grep -q 'LeakSanitizer' <<< "$r"; then
		echo leak
	elif grep -q 'runtime error' <<< "$r"; then
		echo ubsan
	else
		echo report
	fi
}

CMDS=("list -v" "list" "show-topology -o tabular" "list-subsys")

# lane <l> <end>: runs every command of every build in turn until <end>
lane() {
	local l=$1 end=$2 n=0 k cmd nb name bin src d rc kd nulls
	while [ $SECONDS -lt "$end" ]; do
		for cmd in "${CMDS[@]}"; do
			for ((k = 0; k < ${#BUILDS[@]}; k++)); do
				nb=${BUILDS[$(((k + l + n) % ${#BUILDS[@]}))]}
				name=${nb%%=*}
				bin=${nb#*=}
				src=$(dirname "$(dirname "$bin")")
				d=$OUT/lane-$l
				rm -rf "$d"
				mkdir -p "$d"
				# shellcheck disable=SC2086
				ASAN_OPTIONS="log_path=$d/asan:detect_leaks=1" \
				UBSAN_OPTIONS="log_path=$d/ubsan:print_stacktrace=1" \
					timeout 60 "$bin" $cmd > "$d/out" 2> "$d/err"
				rc=$?
				kd=-
				if ls "$d" | grep -qE '^(asan|ubsan)\.'; then
					kd=$(kind "$d" "$src")
					f="$OUT/first/$name-${cmd// /_}-$kd"
					[ -e "$f" ] || cat "$d"/asan* "$d"/ubsan* 2>/dev/null |
						grep -E 'ERROR|SUMMARY|runtime error|^    #[0-9] ' | head -14 > "$f"
				elif [ $rc != 0 ]; then
					# an error without a sanitizer report: keep its message
					f="$OUT/first/$name-${cmd// /_}-exit$rc"
					[ -e "$f" ] || head -5 "$d/err" > "$f"
				fi
				nulls=$(grep -c '(null)' "$d/out")
				printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$l" "$name" "$cmd" "$rc" "$kd" "$nulls" >> "$OUT/runs.tsv"
			done
			n=$((n + 1))
		done
	done
}

end=$((SECONDS + DUR))
for ((w = 1; w <= WORKERS; w++)); do worker "$w" "$end" & done
sleep 5
for ((l = 0; l < LANES; l++)); do lane "$l" "$end" & done
wait
"$CNVME" disconnect-all > /dev/null 2>&1

echo "churn: $DUR s, $WORKERS workers over $NSUB subsystems (loop + tcp each), cycles per worker: $(cat "$OUT"/worker-* | tr '\n' ' ')"
echo
echo "Crashes: an AddressSanitizer error, or an exit code >= 128. name-hash: in nvme_resources_init(), on a controller without a name; table-name / table-state: strdup() of a NULL controller name / state for a table row."
echo
echo "| command | build | runs | crashes | name-hash | table-name | table-state | other crashes | other sanitizer reports | exit 1-127 | lines with (null) |"
echo "|---|---|---|---|---|---|---|---|---|---|---|"
for cmd in "${CMDS[@]}"; do
	for nb in "${BUILDS[@]}"; do
		awk -F'\t' -v b="${nb%%=*}" -v c="$cmd" '
			$2 == b && $3 == c {
				runs++
				k = $5
				if (k == "name-hash") { nh++; crash++ }
				else if (k == "table-name") { tn++; crash++ }
				else if (k == "table-state") { ts++; crash++ }
				else if (k == "table-other" || k == "asan-other" || $4 >= 128) { oc++; crash++; kinds[k "/" $4]++ }
				else if (k != "-") { rep++; kinds[k]++ }
				if (k == "-" && $4 > 0 && $4 < 128) err++
				nulls += $6
			}
			END {
				s = ""
				for (x in kinds) s = s x ": " kinds[x] " "
				printf "| `%s` | %s | %d | %d | %d | %d | %d | %d | %d %s | %d | %d |\n", c, b, runs, crash, nh, tn, ts, oc, rep, s, err, nulls
			}' "$OUT/runs.tsv"
	done
done
echo
echo "first sanitizer report per build, command and kind:"
for f in "$OUT"/first/*; do
	[ -s "$f" ] || continue
	echo "--- $(basename "$f")"
	cat "$f"
done
