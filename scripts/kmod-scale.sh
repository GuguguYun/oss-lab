#!/bin/bash
# kmod at scale: time depmod / modprobe / modinfo / lsmod of several builds on
# the same fake module trees and print markdown table rows.
#
# usage: kmod-scale.sh <test> <n>...
#   BUILDS="name=bindir ..."  bindir holds depmod, modprobe, modinfo, lsmod
#   WORK=<dir>                scratch space (one tree per test and size)
#   GEN=<path to kmod-fake-modules.py>
#   LIMIT=<seconds per command, default 600>
#   ASLIMIT=<address space limit per command in bytes, default unlimited>
#
# Rows: | test | n | build | seconds | max RSS (MB) | exit | stderr lines | output |
set -u

KVER=6.0.0-fake
LIMIT=${LIMIT:-600}
test=$1
shift

# run <tag> <cmd...>: time one command, keep stdout/stderr under $WORK/log
run() {
	local tag=$1
	shift
	mkdir -p "$WORK/log"
	/usr/bin/time -f '%e %M' -o "$WORK/log/$tag.time" timeout "$LIMIT" \
		prlimit --as="${ASLIMIT:-unlimited}" "$@" > "$WORK/log/$tag.out" 2> "$WORK/log/$tag.err"
	echo $? > "$WORK/log/$tag.rc"
}

# row <test> <n> <build> <tag> <output description>
row() {
	local t s m rc errl
	t=$(tail -1 "$WORK/log/$4.time")
	s=${t% *}
	m=$(( ${t#* } / 1024 ))
	rc=$(cat "$WORK/log/$4.rc")
	[ "$rc" = 124 ] && s=">$LIMIT (timeout)"
	errl=$(wc -l < "$WORK/log/$4.err")
	echo "| $1 | $2 | $3 | $s | $m | $rc | $errl | $5 |"
}

# tree <name> <generator args...>: fake /lib/modules/$KVER below $WORK/<name>
tree() {
	local base=$WORK/$1
	shift
	if [ ! -d "$base" ]; then
		mkdir -p "$base/lib/modules/$KVER/kernel"
		python3 -I "$GEN" --out "$base/lib/modules/$KVER/kernel/fake" \
			--order "$base/lib/modules/$KVER/modules.order.tmp" "$@"
		sed 's|^|kernel/|' "$base/lib/modules/$KVER/modules.order.tmp" \
			> "$base/lib/modules/$KVER/modules.order"
		rm -f "$base/lib/modules/$KVER/modules.order.tmp"
	fi
	echo "$base"
}

clean_out() {
	find "$1/lib/modules/$KVER" -maxdepth 1 -name 'modules.*' ! -name modules.order \
		! -name modules.builtin ! -name modules.builtin.modinfo -delete
}

depsum() {
	local f=$1/lib/modules/$KVER/modules.dep
	if [ -f "$f" ]; then
		echo "dep $(du -h "$f" | cut -f1) $(wc -l < "$f") lines md5 $(sort "$f" | md5sum | cut -c1-8)"
	else
		echo "no modules.dep"
	fi
}

builds() {
	for b in $BUILDS; do echo "$b"; done
}

case $test in
depmod-groups | depmod-modversions)
	# full depmod, then depmod -A with nothing changed
	for n in "$@"; do
		extra=()
		[ "$test" = depmod-modversions ] && extra=(--modversions)
		base=$(tree "$test-$n" --count "$n" --shape groups "${extra[@]}")
		for b in $(builds); do
			name=${b%%=*} dir=${b#*=}
			clean_out "$base"
			run "$test-$n-$name" "$dir/depmod" -b "$base" "$KVER"
			row "$test" "$n" "$name" "$test-$n-$name" "$(depsum "$base")"
			run "$test-$n-$name-A" "$dir/depmod" -A -b "$base" "$KVER"
			row "$test -A" "$n" "$name" "$test-$n-$name-A" "-"
		done
	done
	;;
depmod-wide)
	# 200 modules that each import n symbols out of 50 x 400 exported (with
	# __versions, so libkmod pairs every undefined symbol with its CRC)
	for n in "$@"; do
		base=$(tree "$test-$n" --count 250 --shape groups --core 50 --exports 400 \
			--core-imports "$n" --imports 0 --group 1 --aliases 1 --modversions)
		for b in $(builds); do
			name=${b%%=*} dir=${b#*=}
			clean_out "$base"
			run "$test-$n-$name" "$dir/depmod" -b "$base" "$KVER"
			row "$test" "$n" "$name" "$test-$n-$name" "$(depsum "$base")"
		done
	done
	;;
depmod-chain | depmod-ring | depmod-pairs)
	shape=${test#depmod-}
	for n in "$@"; do
		base=$(tree "$test-$n" --count "$n" --shape "$shape" --aliases 1 --exports 1)
		for b in $(builds); do
			name=${b%%=*} dir=${b#*=}
			clean_out "$base"
			run "$test-$n-$name" "$dir/depmod" -b "$base" "$KVER"
			row "$test" "$n" "$name" "$test-$n-$name" \
				"$(depsum "$base"), stderr $(du -h "$WORK/log/$test-$n-$name.err" | cut -f1)"
			if [ "$shape" = chain ]; then
				last=fk$((n - 1))
				run "$test-$n-$name-D" "$dir/modprobe" -d "$base" -S "$KVER" -C /dev/null \
					--show-depends "$last"
				row "modprobe -D tail" "$n" "$name" "$test-$n-$name-D" \
					"$(wc -l < "$WORK/log/$test-$n-$name-D.out") lines"
				run "$test-$n-$name-I" "$dir/modinfo" -b "$base" -k "$KVER" "$last"
				row "modinfo tail" "$n" "$name" "$test-$n-$name-I" \
					"$(wc -l < "$WORK/log/$test-$n-$name-I.out") lines"
			fi
		done
	done
	;;
modprobe-config)
	# n lines each of alias / options / blacklist / softdep / install in
	# modprobe.d, on a 10000-module tree
	base=$(tree "modprobe-base" --count 10000 --shape groups)
	for b in $(builds); do
		dir=${b#*=}
		clean_out "$base"
		"$dir/depmod" -b "$base" "$KVER"
		break
	done
	for kind in alias options blacklist softdep install; do
		for n in "$@"; do
			conf=$WORK/conf-$kind-$n
			mkdir -p "$conf"
			python3 -I - "$conf/big.conf" "$kind" "$n" <<-'EOF'
				import sys
				path, kind, n = sys.argv[1], sys.argv[2], int(sys.argv[3])
				with open(path, "w") as f:
				    for i in range(n):
				        m = i % 10000
				        if kind == "alias":
				            f.write(f"alias cfgalias{i} fk{m}\n")
				        elif kind == "options":
				            f.write(f"options fk{m} p{i}=1\n")
				        elif kind == "blacklist":
				            f.write(f"blacklist fk{m}\n")
				        elif kind == "softdep":
				            f.write(f"softdep fk{m} pre: fk{(m + 1) % 10000} post: fk{(m + 2) % 10000}\n")
				        elif kind == "install":
				            f.write(f"install fk{m} /bin/true {i}\n")
			EOF
			last=fk9999
			[ "$kind" = alias ] && last=cfgalias$((n - 1))
			for b in $(builds); do
				name=${b%%=*} dir=${b#*=}
				run "cfg-$kind-$n-$name-c" "$dir/modprobe" -d "$base" -S "$KVER" -C "$conf" -c
				row "modprobe -c ($kind)" "$n" "$name" "cfg-$kind-$n-$name-c" \
					"$(wc -l < "$WORK/log/cfg-$kind-$n-$name-c.out") lines"
				run "cfg-$kind-$n-$name-D" "$dir/modprobe" -d "$base" -S "$KVER" -C "$conf" \
					--show-depends "$last"
				row "modprobe -D ($kind)" "$n" "$name" "cfg-$kind-$n-$name-D" \
					"$(wc -l < "$WORK/log/cfg-$kind-$n-$name-D.out") lines"
				if [ "$kind" = alias ]; then
					run "cfg-$kind-$n-$name-R" "$dir/modprobe" -d "$base" -S "$KVER" -C "$conf" \
						-R "$last"
					row "modprobe -R ($kind)" "$n" "$name" "cfg-$kind-$n-$name-R" \
						"$(cat "$WORK/log/cfg-$kind-$n-$name-R.out" | head -1)"
				fi
			done
		done
	done
	;;
depmod-config)
	# n override / external lines in depmod.d on a 10000-module tree
	base=$(tree "depmodcfg-base" --count 10000 --shape groups)
	for kind in override search; do
		for n in "$@"; do
			conf=$WORK/dconf-$kind-$n
			mkdir -p "$conf"
			python3 -I - "$conf/big.conf" "$kind" "$n" <<-'EOF'
				import sys
				path, kind, n = sys.argv[1], sys.argv[2], int(sys.argv[3])
				with open(path, "w") as f:
				    if kind == "search":
				        f.write("search " + " ".join(f"s{i}" for i in range(n)) + " built-in\n")
				    else:
				        for i in range(n):
				            f.write(f"override fk{i % 10000} * kernel/fake/d{i % 100}\n")
			EOF
			for b in $(builds); do
				name=${b%%=*} dir=${b#*=}
				clean_out "$base"
				run "dcfg-$kind-$n-$name" "$dir/depmod" -C "$conf" -b "$base" "$KVER"
				row "depmod.d ($kind)" "$n" "$name" "dcfg-$kind-$n-$name" "$(depsum "$base")"
			done
		done
	done
	;;
modinfo-many)
	# one modinfo call with n module names
	base=$(tree "modinfo-base" --count 50000 --shape groups)
	for b in $(builds); do
		dir=${b#*=}
		clean_out "$base"
		"$dir/depmod" -b "$base" "$KVER"
		break
	done
	for n in "$@"; do
		mapfile -t mods < <(seq 0 $((n - 1)) | sed 's/^/fk/')
		for b in $(builds); do
			name=${b%%=*} dir=${b#*=}
			run "modinfo-$n-$name" "$dir/modinfo" -b "$base" -k "$KVER" -F alias "${mods[@]}"
			row "modinfo -F alias" "$n" "$name" "modinfo-$n-$name" \
				"$(wc -l < "$WORK/log/modinfo-$n-$name.out") lines"
		done
	done
	;;
lsmod)
	# fake /proc/modules + /sys/module with n loaded modules (needs root;
	# run under unshare -m)
	for n in "$@"; do
		root=$WORK/lsmod-$n
		mkdir -p "$root/sys"
		python3 -I - "$root" "$n" <<-'EOF'
			import os, sys
			root, n = sys.argv[1], int(sys.argv[2])
			with open(os.path.join(root, "modules"), "w") as f:
			    for i in range(n):
			        users = ",".join(f"lm{j}" for j in range(i + 1, min(i + 4, n))) or "-"
			        f.write(f"lm{i} {4096 + i} {min(3, n - i - 1)} {users}, Live 0x0000000000000000\n")
			for i in range(n):
			    d = os.path.join(root, "sys", f"lm{i}")
			    os.makedirs(os.path.join(d, "holders"), exist_ok=True)
			    with open(os.path.join(d, "coresize"), "w") as f:
			        f.write(f"{4096 + i}\n")
			    with open(os.path.join(d, "refcnt"), "w") as f:
			        f.write("0\n")
			    with open(os.path.join(d, "initstate"), "w") as f:
			        f.write("live\n")
		EOF
		mount --bind "$root/modules" /proc/modules
		mount --bind "$root/sys" /sys/module
		for b in $(builds); do
			name=${b%%=*} dir=${b#*=}
			run "lsmod-$n-$name" "$dir/lsmod"
			row "lsmod" "$n" "$name" "lsmod-$n-$name" \
				"$(wc -l < "$WORK/log/lsmod-$n-$name.out") lines"
		done
		umount /sys/module
		umount /proc/modules
	done
	;;
depmod-real)
	# the runner kernel's own modules, copied n times (copy k renames every
	# module to <name>_c<k>, so the copies are distinct modules exporting the
	# same symbols)
	src=/lib/modules/$(uname -r)
	for n in "$@"; do
		base=$WORK/real-$n
		if [ ! -d "$base" ]; then
			mkdir -p "$base/lib/modules/$KVER"
			cp -a "$src/kernel" "$base/lib/modules/$KVER/kernel"
			cp "$src/modules.order" "$src/modules.builtin" "$src/modules.builtin.modinfo" \
				"$base/lib/modules/$KVER/" 2> /dev/null
			for k in $(seq 2 "$n"); do
				(cd "$src/kernel" && find . -name '*.ko*' -print0) |
					while IFS= read -r -d '' f; do
						d=$base/lib/modules/$KVER/copy$k/${f%/*}
						b=${f##*/}
						mkdir -p "$d"
						cp "$src/kernel/$f" "$d/${b%%.ko*}_c$k.ko${b#*.ko}"
					done
			done
		fi
		count=$(find "$base/lib/modules/$KVER" -name '*.ko*' | wc -l)
		for b in $(builds); do
			name=${b%%=*} dir=${b#*=}
			clean_out "$base"
			run "real-$n-$name" "$dir/depmod" -b "$base" "$KVER"
			row "depmod real x$n" "$count" "$name" "real-$n-$name" "$(depsum "$base")"
			run "real-$n-$name-A" "$dir/depmod" -A -b "$base" "$KVER"
			row "depmod real x$n -A" "$count" "$name" "real-$n-$name-A" "-"
		done
	done
	;;
depmod-generic)
	# the modules of Ubuntu's generic kernel (linux-modules + -extra), n runs
	# of each build; plus how many __versions entries the biggest modules have
	base=$WORK/generic
	mkdir -p "$WORK/log"
	if [ ! -d "$base" ]; then
		img=$(apt-cache depends linux-image-generic | grep -o 'linux-image-[0-9][^ ]*-generic' | head -1)
		kv=${img#linux-image-}
		mkdir -p "$WORK/debs" "$base"
		(cd "$WORK/debs" && apt-get download "linux-modules-$kv" "linux-modules-extra-$kv" > /dev/null)
		for d in "$WORK"/debs/*.deb; do dpkg-deb -x "$d" "$WORK/debs/x"; done
		src=$(find "$WORK/debs/x" -maxdepth 4 -type d -path "*/modules/$kv" | head -1)
		mkdir -p "$base/lib/modules"
		mv "$src" "$base/lib/modules/$KVER"
		echo "generic kernel $kv: $(find "$base/lib/modules/$KVER" -name '*.ko*' | wc -l) modules" >&2
		first=${BUILDS%% *}
		first=${first#*=}
		find "$base/lib/modules/$KVER" -name '*.ko*' | while read -r m; do
			echo "$("$first/modprobe" --dump-modversions "$m" 2> /dev/null | wc -l) ${m##*/}"
		done | sort -rn > "$WORK/log/versions-count.txt"
	fi
	for i in $(seq 1 "${1:-3}"); do
		for b in $(builds); do
			name=${b%%=*} dir=${b#*=}
			clean_out "$base"
			run "generic-$i-$name" "$dir/depmod" -b "$base" "$KVER"
			row "depmod generic run $i" "$(find "$base/lib/modules/$KVER" -name '*.ko*' | wc -l)" \
				"$name" "generic-$i-$name" "$(depsum "$base")"
		done
	done
	if command -v valgrind > /dev/null; then
		for b in $(builds); do
			name=${b%%=*} dir=${b#*=}
			[ "$name" = ubuntu ] && continue
			clean_out "$base"
			valgrind --tool=callgrind --callgrind-out-file="$WORK/log/callgrind-$name" \
				"$dir/depmod" -b "$base" "$KVER" > /dev/null 2>&1
			callgrind_annotate --inclusive=yes "$WORK/log/callgrind-$name" 2> /dev/null |
				head -60 > "$WORK/log/callgrind-$name.txt"
		done
	fi
	echo
	echo "modules with the most __versions entries (of $(wc -l < "$WORK/log/versions-count.txt")):"
	echo
	echo '```'
	head -12 "$WORK/log/versions-count.txt"
	awk '{ n++; s += $1; q += $1 * $1 } END { printf "total entries %d, sum of squares %d\n", s, q }' \
		"$WORK/log/versions-count.txt"
	echo '```'
	for f in "$WORK"/log/callgrind-*.txt; do
		[ -f "$f" ] || continue
		echo
		echo "callgrind, inclusive Ir, ${f##*/callgrind-}:"
		echo
		echo '```'
		grep -E 'PROGRAM TOTALS|depmod_load|kmod_elf_|kmod_module_get_dependency_symbols|strnlen|hash_(add|find)|depmod_output|depmod_calculate|kmod_module_new_from_path|kmod_file|zstd|ZSTD_decompress' "$f" | head -25
		echo '```'
	done
	;;
softdep-profile)
	# modprobe -D through softdeps that chain all 2000 modules of a tree:
	# n config lines, timed for every build, then callgrind for each build
	# at the first n (fnmatch calls and the most expensive functions)
	base=$(tree "softdep-profile" --count 2000 --shape groups --core 20 --group 20)
	for b in $(builds); do
		dir=${b#*=}
		clean_out "$base"
		"$dir/depmod" -b "$base" "$KVER" 2> /dev/null
		break
	done
	for n in "$@"; do
		conf=$WORK/sdprof-$n
		mkdir -p "$conf"
		for i in $(seq 0 $((n - 1))); do
			m=$((i % 2000))
			echo "softdep fk$m pre: fk$(((m + 1) % 2000)) post: fk$(((m + 2) % 2000))"
		done > "$conf/big.conf"
		for b in $(builds); do
			name=${b%%=*} dir=${b#*=}
			run "sdprof-$n-$name" "$dir/modprobe" -d "$base" -S "$KVER" -C "$conf" \
				--show-depends fk1999
			row "modprobe -D (softdep chain)" "$n" "$name" "sdprof-$n-$name" \
				"$(wc -l < "$WORK/log/sdprof-$n-$name.out") lines"
		done
	done
	if command -v valgrind > /dev/null; then
		n=$1
		for b in $(builds); do
			name=${b%%=*} dir=${b#*=}
			valgrind --tool=callgrind --callgrind-out-file="$WORK/log/sdcg-$name" \
				"$dir/modprobe" -d "$base" -S "$KVER" -C "$WORK/sdprof-$n" \
				--show-depends fk1999 > /dev/null 2>&1
			echo
			echo "callgrind $name, $n lines, inclusive:"
			echo
			echo '```'
			callgrind_annotate --inclusive=yes "$WORK/log/sdcg-$name" 2> /dev/null |
				grep -vE '^-|^$|Ir  *file:function|^Profile|^Events|^Thresh|^Include|^User|^Command|^Data|^Trigger|^Part' |
				head -30 | cut -c1-150
			echo '```'
			echo
			echo "callers of fnmatch ($name):"
			echo
			echo '```'
			callgrind_annotate --tree=caller "$WORK/log/sdcg-$name" 2> /dev/null |
				grep -B12 '\* .*fnmatch' | grep -E 'calls|fnmatch' | head -20 | cut -c1-150
			echo '```'
		done
	fi
	;;
graphs)
	# small hand-made dependency graphs around depmod's cycle report and
	# modprobe -r's softdep handling; n = diamond depths after a cycle.
	# A depmod that never ends eats the runner's memory in seconds: cap it.
	LIMIT=60
	ASLIMIT=$((2 * 1024 * 1024 * 1024))
	mkdir -p "$WORK/log" "$WORK/spec"
	errs() {
		grep -v 'modules.builtin' "$WORK/log/$1.err" | head -6 | cut -c1-160 |
			sed 's/|/\\|/g' | paste -sd'~' - | sed 's/~/<br>/g'
	}
	graph() {
		local name=$1 spec=$WORK/spec/$1
		base=$(tree "graph-$name" --spec "$spec")
		for b in $(builds); do
			bn=${b%%=*} dir=${b#*=}
			clean_out "$base"
			run "graph-$name-$bn" "$dir/depmod" -b "$base" "$KVER"
			row "depmod graph" "$name" "$bn" "graph-$name-$bn" "$(errs "graph-$name-$bn")"
		done
	}
	printf 'cya: cyb cyc\ncyb: cya\ncyc: cyd\ncyd: cyc\n' > "$WORK/spec/cycle-then-cycle"
	graph cycle-then-cycle
	for p in da xa ma za; do
		printf '%s1: %s2 %s3\n%s2: %s1\n%s3: %s4\n%s4:\n' $p $p $p $p $p $p $p $p > "$WORK/spec/cycle-then-chain-$p"
		graph "cycle-then-chain-$p"
	done
	printf 'sl1: sl1\n' > "$WORK/spec/self-loop"
	graph self-loop
	{
		leaves=$(seq -f 'asl%g' 1 100 | paste -sd' ' -)
		echo "asa: $leaves asb"
		echo "asb: $leaves asc"
		echo "asc: asa"
		for l in $leaves; do echo "$l:"; done
	} > "$WORK/spec/shared-leaves"
	graph shared-leaves
	for depth in "$@"; do
		{
			echo "dma: dmb dmx0"
			echo "dmb: dma"
			for i in $(seq 0 $((depth - 1))); do
				echo "dmx$i: dmy$i dmz$i"
				echo "dmy$i: dmx$((i + 1))"
				echo "dmz$i: dmx$((i + 1))"
			done
			echo "dmx$depth:"
		} > "$WORK/spec/diamonds-$depth"
		graph "diamonds-$depth"
	done

	# modprobe -r with softdeps that point back (no root needed with -D or
	# with remove commands)
	base=$(tree "graph-softdep" --spec <(printf 'sdp:\nsdq:\n'))
	for b in $(builds); do
		dir=${b#*=}
		clean_out "$base"
		"$dir/depmod" -b "$base" "$KVER" 2> /dev/null
		break
	done
	mkdir -p "$WORK/sdconf"
	printf 'softdep sdp post: sdq\nsoftdep sdq post: sdp\n' > "$WORK/sdconf/mutual.conf"
	printf 'softdep sdp post: sdp\n' > "$WORK/sdconf/self.conf"
	printf 'remove sdp /bin/true\nremove sdq /bin/true\nsoftdep sdp post: sdq\nsoftdep sdq post: sdp\n' \
		> "$WORK/sdconf/remove.conf"
	printf 'softdep sdp pre: sdq\nsoftdep sdq pre: sdp\n' > "$WORK/sdconf/load.conf"
	for c in mutual self remove load; do
		args=(-r -D)
		[ $c = remove ] && args=(-r -n -v)
		[ $c = load ] && args=(-D)
		for b in $(builds); do
			bn=${b%%=*} dir=${b#*=}
			run "sd-$c-$bn" "$dir/modprobe" -d "$base" -S "$KVER" -C "$WORK/sdconf/$c.conf" \
				"${args[@]}" sdp
			row "modprobe ${args[*]} sdp" "softdep $c" "$bn" "sd-$c-$bn" \
				"$(head -3 "$WORK/log/sd-$c-$bn.out" | paste -sd' ' - | cut -c1-80) $(errs "sd-$c-$bn")"
		done
	done
	;;
elf-stats)
	# __versions entries and undefined symbols of the real modules of the
	# runner kernel and of Ubuntu's generic kernel (readelf on the
	# decompressed .ko); n = how many of the biggest modules to list
	mkdir -p "$WORK/log" "$WORK/ko"
	img=$(apt-cache depends linux-image-generic | grep -o 'linux-image-[0-9][^ ]*-generic' | head -1)
	kv=${img#linux-image-}
	mkdir -p "$WORK/debs"
	(cd "$WORK/debs" && apt-get download "linux-modules-$kv" "linux-modules-extra-$kv" > /dev/null)
	for d in "$WORK"/debs/*.deb; do dpkg-deb -x "$d" "$WORK/debs/x"; done
	gen=$(find "$WORK/debs/x" -maxdepth 4 -type d -path "*/modules/$kv" | head -1)
	for src in "/lib/modules/$(uname -r)" "$gen"; do
		find "$src" -name '*.ko*' | while read -r m; do
			case $m in
			*.zst) zstd -qdc "$m" > "$WORK/ko/m.ko" ;;
			*.xz) xz -dc "$m" > "$WORK/ko/m.ko" ;;
			*.gz) gzip -dc "$m" > "$WORK/ko/m.ko" ;;
			*) cp "$m" "$WORK/ko/m.ko" ;;
			esac
			# Name Type Address Off Size: the size is 4 fields after the name
			v=$(readelf -SW "$WORK/ko/m.ko" |
				awk '{ for (i = 1; i < NF; i++) if ($i == "__versions") print $(i + 4) }')
			u=$(readelf -sW "$WORK/ko/m.ko" | awk '$7 == "UND" && $8 != "" { n++ } END { print n + 0 }')
			echo "$(( ${v:+16#$v} + 0 )) $u ${m##*/}" | awk '{ print int($1 / 64), $2, $3 }'
		done | sort -rn > "$WORK/log/elf-$(basename "$src").txt"
		f=$WORK/log/elf-$(basename "$src").txt
		echo
		echo "$src: $(wc -l < "$f") modules, $(awk '$1 > 0' "$f" | wc -l) with __versions"
		echo
		echo '```'
		echo "versions undefined module"
		head -"${1:-15}" "$f"
		awk '{ s += $1; q += $1 * $1; u += $2 } END { printf "total __versions %d, sum of squares %d, undefined %d\n", s, q, u }' "$f"
		echo '```'
	done
	;;
*)
	echo "unknown test $test" >&2
	exit 2
	;;
esac
