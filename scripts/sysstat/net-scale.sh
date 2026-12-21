#!/bin/bash
# Time sar / sadf against N dummy network interfaces.
# net-scale.sh <n> <records> <churn yes|no> <label>=<build dir>...
# A build dir holds sar, sadf and sadc ("system" points at the Ubuntu
# package: /usr/bin/sar, /usr/bin/sadf, /usr/lib/sysstat/sadc).
# Prints markdown table rows; files go to out/<n>/.
set -u

n=$1 records=$2 churn=$3
shift 3
out=out/$n
mkdir -p "$out"
skip=out/skip			# commands that timed out at a smaller n

bin() {	# bin <dir> <tool>
	if [ "$1" = system ]; then
		case $2 in sadc) echo /usr/lib/sysstat/sadc ;; *) echo "/usr/bin/$2" ;; esac
	else
		echo "$1/$2"
	fi
}

# Interfaces d1..dN get ifindex 100000+i, so low indexes stay free for
# the churn interfaces below.
have=$(ip -o link show type dummy | grep -c ' d[0-9]*:')
s=$(date +%s%N)
for i in $(seq $((have + 1)) "$n"); do
	echo "link add d$i index $((100000 + i)) type dummy"
done | sudo ip -batch - || exit 1
e=$(date +%s%N)
echo "<!-- n=$n: created $((n - have)) interfaces in $(( (e - s) / 1000000 )) ms;" \
	"/proc/net/dev has $(( $(wc -l < /proc/net/dev) - 2 )) interfaces;" \
	"first: $(awk -F: 'NR > 2 { gsub(/ /, "", $1); print $1 }' /proc/net/dev | head -3 | tr '\n' ' ')" \
	"last: $(awk -F: 'NR > 2 { gsub(/ /, "", $1); print $1 }' /proc/net/dev | tail -1) -->"

run() {	# run <label> <case> <file label> <command...>
	local label=$1 case=$2 tag=$3 key rc t rss lines
	shift 3
	key="$label $case"
	last="$out/$label-$tag-${case//[^a-zA-Z0-9]/_}.out"
	if grep -qxF "$key" "$skip" 2>/dev/null; then
		printf '| %s | %s | %s | `%s` | skipped (timed out at a smaller n) | | | |\n' \
			"$n" "$label" "$tag" "$case"
		return
	fi
	/usr/bin/time -f '%e %M' -o /tmp/time.out timeout 900 "$@" \
		> "$last" 2> /tmp/cmd.err
	rc=$?
	read -r t rss < <(tail -1 /tmp/time.out)
	lines=$(grep -c . "$last")
	[ $rc = 124 ] && echo "$key" >> "$skip"
	printf '| %s | %s | %s | `%s` | %s | %s | %s | %s |\n' "$n" "$label" "$tag" \
		"$case" "$t" "$rc" "$lines" "$(( rss / 1024 ))"
	if [ $rc != 0 ] && [ $rc != 124 ]; then
		echo "<!-- $key stderr: $(head -c 300 /tmp/cmd.err | tr '\n' ' ') -->"
	fi
}

# collect <file tag>: one data file per distinct sadc, all at the same time.
collect() {
	local tag=$1 spec label dir pids=()
	shift
	for spec in "$@"; do
		label=${spec%%=*} dir=${spec#*=}
		# base and head read the head file unless they are the system build.
		[ "$label" = base ] && continue
		rm -f "$out/$label-$tag.sa"
		"$(bin "$dir" sadc)" 1 $((records + 1)) "$out/$label-$tag.sa" &
		pids+=($!)
	done
	wait "${pids[@]}"
}

datafile() {	# datafile <label> <tag>
	if [ "$1" = base ]; then echo "$out/head-$2.sa"; else echo "$out/$1-$2.sa"; fi
}

readers() {	# readers <tag> <label>=<dir>...
	local tag=$1 spec label dir f
	shift
	for spec in "$@"; do
		label=${spec%%=*} dir=${spec#*=}
		f=$(datafile "$label" "$tag")
		run "$label" "sar -n DEV -f" "$tag" "$(bin "$dir" sar)" -n DEV -f "$f"
		run "$label" "sar -n DEV,EDEV -f" "$tag" "$(bin "$dir" sar)" -n DEV,EDEV -f "$f"
		[ "$label" != system ] &&
			run "$label" "sar -n DEV,EDEV -x -f" "$tag" "$(bin "$dir" sar)" -n DEV,EDEV -x -f "$f"
		run "$label" "sadf -d -- -n DEV" "$tag" "$(bin "$dir" sadf)" -d "$f" -- -n DEV
		run "$label" "sadf -j -- -n DEV" "$tag" "$(bin "$dir" sadf)" -j "$f" -- -n DEV
		run "$label" "sadf -g -- -n DEV" "$tag" "$(bin "$dir" sadf)" -g "$f" -- -n DEV
		tail -c 7 "$last" | grep -q '</svg>' ||
			echo "<!-- $label $tag svg does not end with </svg> -->"
		rm -f "$out/$label-$tag-pcp".*
		run "$label" "sadf -l -- -n DEV" "$tag" "$(bin "$dir" sadf)" -l \
			-O "pcparchive=$out/$label-$tag-pcp" "$f" -- -n DEV
		echo "<!-- $label $tag pcp archive: $(ls -l "$out/$label-$tag-pcp".* 2>/dev/null |
			awk '{ printf "%s %s; ", $9, $5 }') -->"
	done
}

echo "<!-- n=$n: collecting $records intervals -->"
collect static "$@"
readers static "$@"

for spec in "$@"; do
	label=${spec%%=*} dir=${spec#*=}
	run "$label" "sar -n DEV 1 3" live "$(bin "$dir" sar)" -n DEV 1 3
	[ "$label" != system ] &&
		run "$label" "sar -n DEV -x 1 3" live "$(bin "$dir" sar)" -n DEV -x 1 3
done

if [ "$churn" = yes ]; then
	# One new interface per second with a low ifindex, so that it is not
	# appended at the end of /proc/net/dev (printed below).
	(
		for k in $(seq $((records + 3))); do
			sleep 1
			sudo ip link add "c$k" index $((10 + k)) type dummy
		done
	) &
	cpid=$!
	collect churn "$@"
	wait $cpid
	echo "<!-- n=$n churn: first lines now $(awk -F: 'NR > 2 { gsub(/ /, "", $1); print $1 }' /proc/net/dev | head -3 | tr '\n' ' ') -->"
	for k in $(seq $((records + 3))); do
		echo "link del c$k"
	done | sudo ip -batch -
	readers churn "$@"
fi
