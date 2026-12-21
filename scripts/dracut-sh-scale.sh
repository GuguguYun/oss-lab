#!/bin/bash
# Time dracut builds on one scenario at growing sizes, on the same machine.
#
# usage: dracut-sh-scale.sh [-t timeout] [-l limit] [-p] <scenario> "<sizes>" label=src:<tree>|label=sys:<dracut>...
#
#   src:<tree>   a built source tree, run as <tree>/dracut.sh --local
#   sys:<dracut> an installed dracut (e.g. /usr/bin/dracut of the distribution)
#
# Prints markdown table rows.  A build that needs more than <limit> seconds
# (or hits <timeout>) at one size is not run at the larger sizes.  With -p,
# the first src build is run once more with xtrace at the profile size and the
# slowest source lines are printed after the table.
set -u

timeout=900
limit=300
do_profile=
while getopts t:l:p opt; do
	case $opt in
	t) timeout=$OPTARG ;;
	l) limit=$OPTARG ;;
	p) do_profile=1 ;;
	*) exit 2 ;;
	esac
done
shift $((OPTIND - 1))

scenario=$1
sizes=$2
shift 2

here=$(cd "$(dirname "$0")" && pwd)
work=${WORK:-/var/tmp/dsh}
KVER=${KVER:-$(uname -r)}
mkdir -p "$work"/{tmp,out,run,conf,data,noconf} logs profile
logdir=$PWD/logs
profdir=$PWD/profile
export LC_ALL=C

declare -A prev_t stopped

case $scenario in
kernel) default_sizes="hostonly nohostonly" profile_n=nohostonly ;;
kmods) default_sizes="nostrip strip" profile_n=strip ;;
tree) default_sizes="25000 50000 100000 200000" profile_n=50000 ;;
flat) default_sizes="5000 10000 20000 40000" profile_n=10000 ;;
install) default_sizes="10000 25000 50000 100000" profile_n=25000 ;;
drivers | omit) default_sizes="500 1000 2000 4000" profile_n=2000 ;;
dmods) default_sizes="250 500 1000 2000 4000" profile_n=1000 ;;
hostdevs) default_sizes="100 200 400 800" profile_n=200 ;;
lsinitrd) default_sizes="25000 50000 100000 200000" profile_n= ;;
*)
	echo "unknown scenario $scenario" >&2
	exit 2
	;;
esac
[[ $sizes ]] || sizes=$default_sizes

# the first src build also unpacks the images, so all builds are checked alike
ref_lsinitrd=
for b in "$@"; do
	[[ $b == *=src:* ]] && ref_lsinitrd=${b#*=src:}/lsinitrd.sh && break
done

# setup_build <label=kind:path> -> LABEL KIND DRACUT LSINITRD BASEDIR
setup_build() {
	LABEL=${1%%=*}
	local spec=${1#*=}
	KIND=${spec%%:*}
	if [[ $KIND == src ]]; then
		BASEDIR=${spec#src:}
		DRACUT=("$BASEDIR/dracut.sh" --local)
		LSINITRD=$BASEDIR/lsinitrd.sh
	else
		BASEDIR=/usr/lib/dracut
		DRACUT=("${spec#sys:}")
		LSINITRD=$(command -v lsinitrd)
	fi
	ENVV=()
}

module_names() {
	awk -F: '{ n = $1; sub(/.*\//, "", n); sub(/\.ko.*/, "", n); print n }' "/lib/modules/$KVER/modules.dep" | sort -u
}

ensure_kmods() {
	[[ -d $work/kmods/lib/modules/$KVER ]] && return
	mkdir -p "$work/kmods/lib/modules"
	cp -a "/lib/modules/$KVER" "$work/kmods/lib/modules/"
	find "$work/kmods/lib/modules/$KVER" -name '*.ko.zst' -exec zstd -q -d --rm {} +
	find "$work/kmods/lib/modules/$KVER" -name '*.ko.xz' -exec xz -q -d {} +
	depmod -b "$work/kmods" "$KVER"
}

loopdevs=()
detach_loops() {
	local d
	for d in "${loopdevs[@]}"; do losetup -d "$d"; done
	loopdevs=()
}

# prep <n>: input data and dracut arguments (ARGS, CONF) for one size
prep() {
	local n=$1
	ARGS=()
	CONF=$work/conf/$scenario-$n.conf
	: > "$CONF"
	case $scenario in
	kernel)
		[[ $n == hostonly ]] && ARGS=(--hostonly) || ARGS=(--no-hostonly)
		;;
	kmods)
		ensure_kmods
		ARGS=(--no-hostonly --kmoddir "$work/kmods/lib/modules/$KVER")
		[[ $n == nostrip ]] && ARGS+=(--nostrip)
		;;
	tree | flat)
		[[ -d $work/data/$scenario-$n ]] || python3 -I "$here/dracut-sh-gen.py" "$scenario" "$work/data/$scenario-$n" "$n"
		ARGS=(--no-hostonly --no-kernel -m base --include "$work/data/$scenario-$n" /big)
		;;
	install)
		[[ -f $work/data/install-$n.list ]] \
			|| python3 -I "$here/dracut-sh-gen.py" list "/opt/dsh-$n" "$n" > "$work/data/install-$n.list"
		printf 'install_items+=" %s "\n' "$(tr '\n' ' ' < "$work/data/install-$n.list")" > "$CONF"
		ARGS=(--no-hostonly --no-kernel -m base)
		;;
	drivers)
		printf 'add_drivers+=" %s "\n' "$(module_names | head -n "$n" | tr '\n' ' ')" > "$CONF"
		ARGS=(--hostonly -m base)
		;;
	omit)
		printf 'omit_drivers+=" %s "\n' "$(module_names | head -n "$n" | tr '\n' ' ')" > "$CONF"
		ARGS=(--no-hostonly -m "base kernel-modules")
		;;
	dmods)
		ARGS=(--no-hostonly --no-kernel)
		;;
	hostdevs)
		detach_loops
		local i f d list=
		mkdir -p "$work/data/loops"
		for ((i = 0; i < n; i++)); do
			f=$work/data/loops/l$i
			truncate -s 1M "$f"
			d=$(losetup --find --show "$f") || break
			loopdevs+=("$d")
			list+=" $d"
		done
		printf 'add_device+=" %s "\n' "$list" > "$CONF"
		ARGS=(--hostonly)
		;;
	esac
}

# per-build setup that has to be undone (dmods: a copy of the dracut base dir
# with n fake modules added)
build_prep() {
	local n=$1
	[[ $scenario == dmods ]] || return 0
	local copy=$work/base-$LABEL-$n
	rm -rf "$copy"
	cp -a "$BASEDIR" "$copy"
	python3 -I "$here/dracut-sh-gen.py" fakemods "$copy/modules.d" "$n"
	if [[ $KIND == src ]]; then
		DRACUT=("$copy/dracut.sh" --local)
	else
		ENVV=("dracutbasedir=$copy")
	fi
}

build_unprep() {
	local n=$1
	[[ $scenario == dmods ]] && rm -rf "$work/base-$LABEL-$n"
	return 0
}

stamp() {
	local l
	while IFS= read -r l; do printf '%s %s\n' "$EPOCHREALTIME" "$l"; done
}

# slowest steps of a run, from the timestamped -v output
steps() {
	awk '{ ts = $1; sub(/^[^ ]+ /, ""); sub(/^dracut(\[[A-Z]\])?: /, "")
	       if (NR > 1) t[prev] += ts - pts; prev = substr($0, 1, 60); pts = ts }
	     END { for (m in t) printf "%.1f\t%s\n", t[m], m }' "$1" | sort -rn | head -3 \
		| awk -F'\t' '{ gsub(/\|/, "/", $2); printf "%s%s (%ss)", (NR > 1 ? "; " : ""), $2, $1 }'
}

# check the image: number of files, files under /big, hash of names, types, sizes
check_image() {
	local img=$1 u=$work/unpack
	rm -rf "$u"
	mkdir -p "$u"
	[[ -s $img ]] || {
		echo "no image"
		return
	}
	(cd "$u" && "$ref_lsinitrd" --unpack "$img" > /dev/null 2>&1)
	local files big hash
	files=$(cd "$u" && find . -mindepth 1 | wc -l)
	big=$(find "$u/big" "$u/opt" -type f 2> /dev/null | wc -l)
	hash=$(cd "$u" && find . -mindepth 1 \
		! -path './lib/dracut/dracut-*' ! -path './usr/lib/dracut/dracut-*' \
		! -name build-parameter.txt -printf '%P %y %s %l\n' | sort | sha256sum | cut -c1-12)
	printf '%s files, %s in /big,/opt, %s' "$files" "$big" "$hash"
	rm -rf "$u"
}

errors() {
	local log=$1 n
	n=$(grep -cE '\[[EF]\]|FAILED|ERROR|Argument list too long|[Ss]egmentation|cannot be' "$log")
	if ((n > 0)); then
		printf '%s: %s' "$n" "$(grep -m1 -E '\[[EF]\]|FAILED|ERROR|Argument list too long|[Ss]egmentation|cannot be' "$log" | cut -d' ' -f2- | cut -c1-160 | tr '|' '/')"
	else
		printf 0
	fi
}

growth() {
	local key=$1 t=$2
	if [[ ${prev_t[$key]-} && $sizes =~ ^[0-9\ ]+$ ]]; then
		awk -v a="${prev_t[$key]}" -v b="$t" 'BEGIN { if (a > 0.05) printf "x%.2f", b / a; else printf "-" }'
	else
		printf -- -
	fi
}

# readtime <log>: T (seconds), M (max RSS MB), RC from <log>.time of /usr/bin/time
readtime() {
	local m
	read -r T m < <(tail -1 "$1.time")
	T=${T:-0}
	M=$((${m:-0} / 1024))
	RC=$(sed -n 's/.*non-zero status \([0-9]*\).*/\1/p; s/.*terminated by signal \([0-9]*\).*/signal \1/p' "$1.time")
	RC=${RC:-0}
}

run_dracut() {
	local n=$1 b=$2
	setup_build "$b"
	build_prep "$n"
	local log=$logdir/$scenario-$LABEL-$n out=$work/out/$scenario-$LABEL-$n.img
	rm -f "$out"
	(cd "$work/run" && /usr/bin/time -f '%e %M' -o "$log.time" timeout "$timeout" env "${ENVV[@]}" "${DRACUT[@]}" \
		-v --force --kver "$KVER" --tmpdir "$work/tmp" --conf "$CONF" --confdir "$work/noconf" "${ARGS[@]}" "$out" 2>&1 \
		| stamp > "$log.log")
	readtime "$log"
	[[ -s $out ]] || RC="$RC, no image"
	printf '| %s | %s | %s | %s | %s | %s | %s | %s | %s | %s |\n' "$scenario" "$n" "$LABEL" "$T" "$M" "$RC" \
		"$(check_image "$out")" "$(errors "$log.log")" "$(steps "$log.log")" "$(growth "$LABEL" "$T")"
	prev_t[$LABEL]=$T
	build_unprep "$n"
	rm -f "$out"
	((${T%.*} >= limit)) && stopped[$LABEL]=1
	return 0
}

run_lsinitrd() {
	local n=$1 img=$work/out/lsinitrd-$n.img b log names=() i v out
	# one image per size, made by the first src build
	for b in "${builds[@]}"; do
		[[ $b == *=src:* ]] && break
	done
	setup_build "$b"
	prep_tree_args "$n"
	(cd "$work/run" && "${DRACUT[@]}" --force --kver "$KVER" --tmpdir "$work/tmp" --conf "$CONF" --confdir "$work/noconf" \
		--no-hostonly --no-kernel -m base --include "$work/data/tree-$n" /big "$img" > /dev/null 2>&1)
	for ((i = 0; i < 100; i++)); do
		names+=("big/d$(printf %04d $((i * n / 10000)))/f$(printf %06d $((i * n / 100)))")
	done
	for b in "${builds[@]}"; do
		setup_build "$b"
		[[ ${stopped[$LABEL]-} ]] && continue
		for v in list f1 f100 unpack unpack100; do
			log=$logdir/lsinitrd-$v-$LABEL-$n
			rm -rf "$work/unpack"
			mkdir -p "$work/unpack"
			case $v in
			list) /usr/bin/time -f '%e %M' -o "$log.time" timeout "$timeout" "$LSINITRD" "$img" > "$log.out" 2> "$log.err" ;;
			f1) /usr/bin/time -f '%e %M' -o "$log.time" timeout "$timeout" "$LSINITRD" -f "${names[0]}" "$img" > "$log.out" 2> "$log.err" ;;
			f100) /usr/bin/time -f '%e %M' -o "$log.time" timeout "$timeout" "$LSINITRD" "$img" "${names[@]}" > "$log.out" 2> "$log.err" ;;
			unpack) (cd "$work/unpack" && /usr/bin/time -f '%e %M' -o "$log.time" timeout "$timeout" "$LSINITRD" --unpack "$img" > "$log.out" 2> "$log.err") ;;
			unpack100) (cd "$work/unpack" && /usr/bin/time -f '%e %M' -o "$log.time" timeout "$timeout" "$LSINITRD" --unpack "$img" "${names[@]}" > "$log.out" 2> "$log.err") ;;
			esac
			readtime "$log"
			case $v in
			unpack*) out="$(find "$work/unpack" -type f | wc -l) files unpacked" ;;
			*) out="$(wc -l < "$log.out") lines out" ;;
			esac
			printf '| lsinitrd %s | %s | %s | %s | %s | %s | %s | %s | - | %s |\n' "$v" "$n" "$LABEL" "$T" "$M" "$RC" "$out" \
				"$(wc -l < "$log.err") stderr lines" "$(growth "$v-$LABEL" "$T")"
			prev_t[$v-$LABEL]=$T
			((${T%.*} >= limit)) && stopped[$LABEL]=1
		done
	done
	rm -f "$img"
	rm -rf "$work/unpack" "$work/data/tree-$n"
}

prep_tree_args() {
	local n=$1
	CONF=$work/conf/empty.conf
	: > "$CONF"
	[[ -d $work/data/tree-$n ]] || python3 -I "$here/dracut-sh-gen.py" tree "$work/data/tree-$n" "$n"
}

# profile <label=src:...> <n>: xtrace with timestamps, sum of time per source line
profile() {
	local b=$1 n=$2
	setup_build "$b"
	[[ $KIND == src ]] || return 0
	# dinfo() and friends turn xtrace off unless --debug is given, keep it on
	local pcopy=$work/prof-$LABEL
	rm -rf "$pcopy"
	cp -a "$BASEDIR" "$pcopy"
	sed -i 's/^\([[:space:]]*\)set +x$/\1:/' "$pcopy/dracut-logger.sh"
	BASEDIR=$pcopy
	DRACUT=("$pcopy/dracut.sh" --local)
	prep "$n"
	build_prep "$n"
	local tr=$profdir/$scenario-$LABEL-$n.trace out=$work/out/profile.img
	local start end
	start=$EPOCHREALTIME
	(cd "$work/run" && env "${ENVV[@]}" bash -c 'exec 19> "$1"; BASH_XTRACEFD=19; PS4="+ \$EPOCHREALTIME \${BASH_SOURCE##*/}:\${LINENO} "; shift; set -x; . "$0" "$@"' \
		"${DRACUT[0]}" "$tr" "${DRACUT[@]:1}" --force --kver "$KVER" --tmpdir "$work/tmp" --conf "$CONF" --confdir "$work/noconf" \
		"${ARGS[@]}" "$out" > /dev/null 2>&1)
	end=$EPOCHREALTIME
	build_unprep "$n"
	rm -f "$out"
	rm -rf "$pcopy"
	echo "#### xtrace profile: $scenario n=$n build $LABEL ($(awk -v a="$start" -v b="$end" 'BEGIN { printf "%.1f", b - a }') s with xtrace, $(wc -l < "$tr") trace lines)"
	echo
	echo "| seconds | count | file:line | first command |"
	echo "|---|---|---|---|"
	gawk '
	match($0, /^\++ [0-9]+\.[0-9]+ [^ ]+ /) {
		head = substr($0, 1, RLENGTH); cmd = substr($0, RLENGTH + 1)
		split(head, a, " "); ts = a[2]; loc = a[3]
		if (prev != "") { d = ts - pts; if (d > 0) tot[prev] += d }
		cnt[loc]++; if (!(loc in ex)) ex[loc] = substr(cmd, 1, 70)
		prev = loc; pts = ts
	}
	END { for (l in tot) printf "%.3f\t%d\t%s\t%s\n", tot[l], cnt[l], l, ex[l] }' "$tr" | sort -rn | head -25 \
		| awk -F'\t' '{ gsub(/\|/, "/", $4); gsub(/`/, "", $4); printf "| %s | %s | %s | `%s` |\n", $1, $2, $3, $4 }'
	echo
	gzip -f "$tr"
}

builds=("$@")
for n in $sizes; do
	if [[ $scenario == lsinitrd ]]; then
		run_lsinitrd "$n"
		continue
	fi
	prep "$n"
	for b in "${builds[@]}"; do
		setup_build "$b"
		[[ ${stopped[$LABEL]-} ]] && continue
		run_dracut "$n" "$b"
	done
	[[ $scenario == hostdevs ]] && detach_loops
	rm -rf "$work/data/tree-$n" "$work/data/flat-$n" "/opt/dsh-$n"
done

if [[ $do_profile && $profile_n ]]; then
	echo
	for b in "${builds[@]}"; do
		if [[ $b == *=src:* ]]; then
			[[ $scenario == install ]] && python3 -I "$here/dracut-sh-gen.py" list "/opt/dsh-$profile_n" "$profile_n" > /dev/null
			[[ $scenario == tree || $scenario == flat ]] && rm -rf "$work/data/$scenario-$profile_n"
			profile "$b" "$profile_n"
			[[ $scenario == hostdevs ]] && detach_loops
			break
		fi
	done
fi
exit 0
