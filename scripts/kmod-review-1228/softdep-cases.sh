#!/bin/bash
# modprobe -r on softdep loops, for each build in BUILDS="name=bindir ...".
# Two fake modules sdp and sdq, neither loaded. Prints markdown rows.
set -u
GEN=$1
W=$2
KV=6.0.0-fake
root=$W/root
mkdir -p "$root/lib/modules/$KV/kernel" "$W/conf"
printf 'sdp:\nsdq:\n' > "$W/spec"
python3 -I "$GEN" --out "$root/lib/modules/$KV/kernel/fake" \
	--order "$W/order" --spec "$W/spec" > /dev/null
first=${BUILDS%% *}
"${first#*=}/depmod" -b "$root" "$KV"
cat "$root/lib/modules/$KV/modules.dep"

case_conf() {
	case $1 in
	pre) printf 'softdep sdp pre: sdq\nsoftdep sdq pre: sdp\n' ;;
	post) printf 'softdep sdp post: sdq\nsoftdep sdq post: sdp\n' ;;
	mixed) printf 'softdep sdp post: sdq\nsoftdep sdq pre: sdp\n' ;;
	esac
}

echo "| configuration | options | build | exit | seconds | stdout | stderr (first line) |"
echo "|---|---|---|---|---|---|---|"
for c in pre post mixed; do
	case_conf $c > "$W/conf/$c.conf"
	for opts in "-r -D" "-r -D -vvv" "-D"; do
		for b in $BUILDS; do
			name=${b%%=*} dir=${b#*=}
			[ "$opts" = "-r -D -vvv" ] && [ "$name" != head ] && continue
			start=$(date +%s.%N)
			# shellcheck disable=SC2086
			timeout 60 "$dir/modprobe" -d "$root" -S "$KV" -C "$W/conf/$c.conf" $opts sdp \
				> "$W/out" 2> "$W/err"
			rc=$?
			end=$(date +%s.%N)
			[ $rc -gt 128 ] && rc="$rc (signal $((rc - 128)))"
			conf=$(tr '\n' ';' < "$W/conf/$c.conf")
			out=$(tr '\n' ';' < "$W/out" | cut -c1-120)
			err=$(grep -m1 -i 'loop' "$W/err" || head -1 "$W/err")
			printf '| `%s` | `%s` | %s | %s | %.2f | %s | %s |\n' "$conf" "$opts" "$name" "$rc" \
				"$(echo "$end - $start" | bc)" "$out" "${err:0:160}"
		done
	done
done
