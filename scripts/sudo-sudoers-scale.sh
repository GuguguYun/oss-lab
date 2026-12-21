#!/bin/bash
# sudoers at scale: time visudo / cvtsudoers / testsudoers / sudo -l of
# several sudo builds on the same generated sudoers trees and print markdown
# table rows.  Run as root (sudo -l needs the installed setuid binaries and
# a bind mount over each build's sudoers path).
#
# usage: sudo-sudoers-scale.sh <shape> <n>...
#   BUILDS="name=prefix ..."  prefix holds sbin/visudo, bin/cvtsudoers,
#                             bin/sudo, etc/sudoers and (optionally) testsudoers;
#                             name "ubuntu" means the runner's own sudo in /usr
#   WORK=<dir>                scratch space (one tree per shape and size)
#   GEN=<path to sudo-sudoers-gen.py>
#   LIMIT=<seconds per command, default 300>
#
# Rows: | shape | n | build | command | seconds | max RSS (MB) | exit | stderr lines | output |
set -u

LIMIT=${LIMIT:-300}
shape=$1
shift
mkdir -p "$WORK/log"
declare -A timedout

# test users: sbt0 gets the last rule, sbgu is the member of many groups
for u in sbt0 sbgu; do
	id "$u" > /dev/null 2>&1 || useradd -M -N -s /bin/sh "$u"
done
[ -f "$WORK/group.orig" ] || cp /etc/group "$WORK/group.orig"
trap 'cat "$WORK/group.orig" > /etc/group' EXIT

# tag <n> <build> <cmd name>: log file name
tag() {
	printf '%s' "$shape-$1-$2-$3" | tr -c 'A-Za-z0-9=._-' '_'
}

# run <tag> <stdin> <cmd...>: time one command, keep stdout/stderr under $WORK/log
run() {
	local tag=$1 in=$2
	shift 2
	/usr/bin/time -f '%e %M' -o "$WORK/log/$tag.time" timeout -k 10 "$LIMIT" "$@" \
		< "$in" > "$WORK/log/$tag.out" 2> "$WORK/log/$tag.err"
	echo $? > "$WORK/log/$tag.rc"
}

# row <n> <build> <cmd name> <tag>
row() {
	local t s m rc errl out
	t=$(tail -1 "$WORK/log/$4.time")
	s=${t% *}
	m=$(( ${t#* } / 1024 ))
	rc=$(cat "$WORK/log/$4.rc")
	case $rc in
	124 | 137) s=">$LIMIT (timeout)"; timedout[$2/$3]=$1 ;;
	esac
	errl=$(wc -l < "$WORK/log/$4.err")
	out="$(wc -l < "$WORK/log/$4.out") lines md5 $(md5sum < "$WORK/log/$4.out" | cut -c1-8)"
	grep -q 'ERROR: AddressSanitizer\|runtime error:\|LeakSanitizer' "$WORK/log/$4.err" &&
		out="$out, **sanitizer: $(grep -m1 -o 'ERROR: AddressSanitizer: [a-z-]*\|runtime error: .\{0,60\}\|LeakSanitizer' "$WORK/log/$4.err")**"
	[ "$rc" -ge 128 ] && [ "$rc" != 137 ] && out="$out, **signal $((rc - 128))**"
	echo "| $shape | $1 | $2 | $3 | $s | $m | $rc | $errl | $out |"
}

# cmd <n> <build> <name> <stdin> <argv...>: run + row, unless a smaller n timed out
cmd() {
	local n=$1 b=$2 name=$3 in=$4
	shift 4
	if [ -n "${timedout[$b/$name]:-}" ]; then
		echo "| $shape | $n | $b | $name | skipped (timeout at n=${timedout[$b/$name]}) | | | | |"
		return
	fi
	local t
	t=$(tag "$n" "$b" "$name")
	run "$t" "$in" "$@"
	row "$n" "$b" "$name" "$t"
}

# sudo_l <n> <build> <name> <prefix> <sudoers path> <top> [as user] <sudo args...>:
# bind-mount the generated sudoers over the build's own sudoers path
sudo_l() {
	local n=$1 b=$2 name=$3 sudo=$4/bin/sudo path=$5 top=$6 as=$7
	shift 7
	local pre=()
	[ "$as" != root ] && pre=(setpriv --reuid="$as" --regid="$as" --init-groups)
	cmd "$n" "$b" "$name" /dev/null unshare -m --propagation private \
		sh -c 'mount --bind "$1" "$2" && shift 2 && exec "$@"' sh "$top" "$path" \
		"${pre[@]}" "$sudo" "$@"
}

listuser=sbt0
[ "$shape" = groups ] && listuser=sbgu

for n in "$@"; do
	dir=$WORK/$shape-$n
	rm -rf "$dir"
	mkdir -p "$dir"
	mapfile -t tops < <(python3 -I "$GEN" --shape "$shape" --n "$n" --out "$dir")
	top=${tops[0]}
	chown -R root:root "$dir"
	chmod -R go-w "$dir"
	if [ "$shape" = groups ]; then
		# sbgu in sbx0..sbx(n-1), gid 100000 + i
		{
			cat "$WORK/group.orig"
			for ((i = 0; i < n; i++)); do echo "sbx$i:x:$((100000 + i)):sbgu"; done
		} > /etc/group
		echo "<!-- sbgu: $(id -G sbgu | wc -w) groups -->"
	fi
	for b in $BUILDS; do
		name=${b%%=*} p=${b#*=}
		if [ "$name" = ubuntu ]; then
			visudo=/usr/sbin/visudo cvt=/usr/bin/cvtsudoers path=/etc/sudoers ts= p=/usr
		else
			visudo=$p/sbin/visudo cvt=$p/bin/cvtsudoers path=$p/etc/sudoers ts=$p/testsudoers
		fi
		[ -x "$cvt" ] || cvt=
		export LD_LIBRARY_PATH=$p/libexec/sudo
		case $shape in
		merge-*)
			[ -n "$cvt" ] || continue
			cmd "$n" "$name" "cvtsudoers -f sudoers (merge ${#tops[@]})" /dev/null "$cvt" -f sudoers "${tops[@]}"
			cmd "$n" "$name" "cvtsudoers -f json (merge ${#tops[@]})" /dev/null "$cvt" -f json "${tops[@]}"
			cmd "$n" "$name" "cvtsudoers -f sudoers ${tops[0]##*/}" /dev/null "$cvt" -f sudoers "${tops[0]}"
			;;
		ldif-wide)
			[ -n "$cvt" ] || continue
			cmd "$n" "$name" "cvtsudoers -i ldif -f sudoers" /dev/null "$cvt" -i ldif -f sudoers "$top"
			cmd "$n" "$name" "cvtsudoers -i ldif -f json" /dev/null "$cvt" -i ldif -f json "$top"
			cmd "$n" "$name" "cvtsudoers -i ldif -f ldif" /dev/null "$cvt" -i ldif -f ldif \
				-b ou=SUDOers,dc=example,dc=com "$top"
			[ -n "$ts" ] && cmd "$n" "$name" "testsudoers -i ldif" "$top" \
				"$ts" -i ldif sbt0 /usr/bin/env sblast
			;;
		*)
			cmd "$n" "$name" "visudo -c -f" /dev/null "$visudo" -c -f "$top"
			if [ -n "$cvt" ]; then
				cmd "$n" "$name" "cvtsudoers -f sudoers" /dev/null "$cvt" -f sudoers "$top"
				cmd "$n" "$name" "cvtsudoers -f json" /dev/null "$cvt" -f json "$top"
				cmd "$n" "$name" "cvtsudoers -f csv" /dev/null "$cvt" -f csv "$top"
				cmd "$n" "$name" "cvtsudoers -f ldif" /dev/null "$cvt" -f ldif \
					-b ou=SUDOers,dc=example,dc=com "$top"
				ldif=$WORK/log/$(tag "$n" "$name" "cvtsudoers -f ldif").out
				[ -s "$ldif" ] && cmd "$n" "$name" "cvtsudoers -i ldif -f sudoers" /dev/null \
					"$cvt" -i ldif -f sudoers "$ldif"
				cmd "$n" "$name" "cvtsudoers -m user=$listuser -p" /dev/null "$cvt" -f sudoers \
					-m user=$listuser -p "$top"
				case $shape in alias* | includedir)
					cmd "$n" "$name" "cvtsudoers -e" /dev/null "$cvt" -e -f sudoers "$top" ;;
				esac
				case $shape in defaults)
					cmd "$n" "$name" "cvtsudoers -d user" /dev/null "$cvt" -d user -f sudoers "$top" ;;
				esac
			fi
			if [ -n "$ts" ]; then
				cmd "$n" "$name" "testsudoers <user> <cmd>" "$top" "$ts" $listuser /usr/bin/env sblast
				cmd "$n" "$name" "testsudoers -l" "$top" "$ts" -l $listuser
			fi
			sudo_l "$n" "$name" "sudo -U $listuser -l" "$p" "$path" "$top" root -U $listuser -l
			sudo_l "$n" "$name" "sudo -U $listuser -ll" "$p" "$path" "$top" root -U $listuser -ll
			sudo_l "$n" "$name" "sudo -U $listuser -l <cmd>" "$p" "$path" "$top" root \
				-U $listuser -l /usr/bin/env sblast
			[ "$shape" = groups ] && sudo_l "$n" "$name" "sudo -n -l (as sbgu)" "$p" "$path" "$top" \
				sbgu -n -l
			;;
		esac
	done
done
