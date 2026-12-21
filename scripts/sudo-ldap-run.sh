#!/bin/bash
# Time sudo against the LDAP tiers made by sudo-ldap-gen.py.
# usage (as root): sudo-ldap-run.sh <data dir> <work dir> <impl>=<prefix>...
#   impl "ubuntu" means the distro sudo-ldap package (/usr/bin/sudo,
#   /etc/sudo-ldap.conf, /etc/nsswitch.conf); anything else is a build
#   installed under <prefix> with its ldap.conf and nsswitch.conf in
#   <prefix>/etc.
# Writes <work>/results.tsv and <work>/filters.tsv, outputs in <work>/out.
set -uo pipefail
data=$1 work=$2; shift 2
impls=("$@")
mkdir -p "$work/out"
# /usr/bin/time runs as the test user, which cannot get into the
# runner's home directory, so keep its output file under /tmp.
tmpd=$(mktemp -d /tmp/sudo-ldap-run.XXXXXX)
chmod 1777 "$tmpd"
res=$work/results.tsv flt=$work/filters.tsv
[ -f "$res" ] || printf 'tier\timpl\tcmd\trc\tsec\tuser\tsys\tmaxrss_kb\tlines\tbytes\tmd5\tslapd_ticks\tsan\tstderr\n' > "$res"
[ -f "$flt" ] || printf 'tier\tsearches\tmax_filter_bytes\tentries_found\tnetgroup_searches\n' > "$flt"
LIMIT=${LIMIT:-600}

cp -n /etc/group /etc/group.orig
cp -n /etc/nsswitch.conf /etc/nsswitch.conf.orig
cp "$data/netgroup" /etc/netgroup
sed -i -e '/^netgroup:/d' -e '/^sudoers:/d' /etc/nsswitch.conf
printf 'netgroup: files\nsudoers: files ldap\n' >> /etc/nsswitch.conf
for spec in "${impls[@]}"; do
	[ "${spec%%=*}" = ubuntu ] || echo 'sudoers: files ldap' > "${spec#*=}/etc/nsswitch.conf"
done

slapd_ticks() { awk '{print $14 + $15}' "/proc/$(pidof slapd)/stat"; }

# measure <tier> <impl> <cmd> <user> <argv...>
measure() {
	local tier=$1 impl=$2 cmd=$3 user=$4; shift 4
	local tag="$tier.$impl.$cmd" t="$tmpd/time" s0 s1 rc
	rm -f "$t"
	s0=$(slapd_ticks)
	if [ "$user" = root ]; then
		(cd / && timeout -k 10 "$LIMIT" /usr/bin/time -f '%e %U %S %M' -o "$t" "$@") \
			> "$work/out/$tag.out" 2> "$work/out/$tag.err"
	else
		(cd / && timeout -k 10 "$LIMIT" runuser -u "$user" -- /usr/bin/time -f '%e %U %S %M' -o "$t" "$@") \
			> "$work/out/$tag.out" 2> "$work/out/$tag.err"
	fi
	rc=$?
	s1=$(slapd_ticks)
	local tm="- - - -"
	[ -s "$t" ] && tm=$(tail -1 "$t")
	local san
	san=$(grep -c -E 'ERROR: AddressSanitizer|runtime error:|ERROR: LeakSanitizer' "$work/out/$tag.err")
	local err
	err=$(grep -v -E '^\s*$' "$work/out/$tag.err" | head -1 | cut -c1-160 | tr '\t' ' ')
	printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$tier" "$impl" "$cmd" "$rc" \
		"$(echo "$tm" | tr ' ' '\t')" "$(wc -l < "$work/out/$tag.out")" \
		"$(wc -c < "$work/out/$tag.out")" "$(md5sum < "$work/out/$tag.out" | cut -c1-8)" \
		"$((s1 - s0))" "$san	$err" >> "$res"
	# keep big outputs out of the artifact
	if [ "$(wc -c < "$work/out/$tag.out")" -gt 200000 ]; then
		head -c 200000 "$work/out/$tag.out" > "$work/out/$tag.out.head"
		rm "$work/out/$tag.out"
	fi
}

ldapconf() { # <file> <tier> [extra lines]
	local f=$1 tier=$2; shift 2
	{
		echo "uri ldap://127.0.0.1/"
		echo "sudoers_base ou=${tier%%+*},ou=SUDOers,dc=example,dc=com"
		for l in "$@"; do echo "$l"; done
	} > "$f"
	chmod 644 "$f"
}

while read -r base; do
	[ -n "$base" ] || continue
	variants=("$base")
	case $base in
	e*) variants+=("$base+timed") ;;
	n*) variants+=("$base+ngbase") ;;
	esac
	for tier in "${variants[@]}"; do
		user=ldapu
		extra=()
		case $tier in
		*+timed) extra=("sudoers_timed yes") ;;
		*+ngbase) extra=("netgroup_base ou=netgroup,dc=example,dc=com") ;;
		k*) extra=("netgroup_base ou=nest${tier#k},dc=example,dc=com") ;;
		esac
		cp /etc/group.orig /etc/group
		case $tier in
		g*)
			g=${tier#g}
			user=gu$g
			cat "$data/group-$g.txt" >> /etc/group
			measure "$tier" id ids "$user" id
			echo "$tier: $user in $(runuser -u "$user" -- id -G | wc -w) groups"
			;;
		esac
		measure "$tier" ldapsearch dump root ldapsearch -x -H ldap://127.0.0.1/ -LLL \
			-b "ou=${tier%%+*},ou=SUDOers,dc=example,dc=com" '(objectClass=sudoRole)'
		for spec in "${impls[@]}"; do
			impl=${spec%%=*} prefix=${spec#*=}
			if [ "$impl" = ubuntu ]; then
				conf=/etc/sudo-ldap.conf sudo=/usr/bin/sudo
			else
				conf=$prefix/etc/ldap.conf sudo=$prefix/bin/sudo
			fi
			# one debug pass to record the search filters sudo sends
			ldapconf "$conf" "$tier" "${extra[@]}" "sudoers_debug 1"
			(cd / && timeout -k 10 "$LIMIT" runuser -u "$user" -- "$sudo" -n -l) \
				> /dev/null 2> "$work/out/$tier.$impl.debug"
			printf '%s\t%s\t%s\t%s\t%s\n' "$tier/$impl" \
				"$(grep -c "ldap search '" "$work/out/$tier.$impl.debug")" \
				"$(grep "ldap search '" "$work/out/$tier.$impl.debug" | awk '{ if (length($0) > m) m = length($0) } END { print m + 0 }')" \
				"$(grep -o '[0-9]* entries found' "$work/out/$tier.$impl.debug" | sort | uniq -c | sort -rn | head -5 | awk '{ printf "%s%s x%s", (NR > 1 ? ", " : ""), $2, $1 }')" \
				"$(grep -c 'ldap netgroup search filter' "$work/out/$tier.$impl.debug")" >> "$flt"
			[ "$(wc -c < "$work/out/$tier.$impl.debug")" -gt 100000 ] &&
				head -c 100000 "$work/out/$tier.$impl.debug" > "$work/out/$tier.$impl.debug.head" &&
				rm "$work/out/$tier.$impl.debug"
			ldapconf "$conf" "$tier" "${extra[@]}"
			measure "$tier" "$impl" list "$user" "$sudo" -n -l
			measure "$tier" "$impl" listlong "$user" "$sudo" -n -ll
			measure "$tier" "$impl" listU root "$sudo" -n -U "$user" -l
			measure "$tier" "$impl" check "$user" "$sudo" -n -l /usr/bin/true
			measure "$tier" "$impl" exec "$user" "$sudo" -n /usr/bin/true
			measure "$tier" "$impl" validate "$user" "$sudo" -n -v
		done
		awk -F'\t' -v t="$tier" '$1 == t { printf "%s %s %s rc=%s %ss %sKB\n", $1, $2, $3, $4, $5, $8 }' "$res"
	done
done < "$data/tiers"

cp /etc/group.orig /etc/group
cp /etc/nsswitch.conf.orig /etc/nsswitch.conf
