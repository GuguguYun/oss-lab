#!/bin/bash
# Build sysstat test roots (tests/root1..3) whose /proc/interrupts has
# <hard> interrupt lines and /proc/softirqs <soft> lines. Synthetic lines
# keep the CPU columns of each root's header and grow from root1 to root3.
# mpstat-irq-gen.sh <sysstat source dir> <out dir> <hard> <soft>
# mpstat-irq-gen.sh --real <out dir> <hard>
#   copies this machine's /proc/interrupts and /proc/softirqs to <out dir>
#   and inflates the interrupts copy only (for bind mounts over /proc).
set -eu

# Counted like get_irqcpu_nr(): a ':' at offset 1..15
inflate() {
	awk -v total="$2" -v root="$3" -v kind="$4" '
	function emit(k,   i, j, s) {
		for (i = 0; i < k; i++) {
			if (kind == "hard")
				s = sprintf("%5d:", 1000 + i)
			else
				s = sprintf("%12s:", "SOFT" i)
			for (j = 0; j < ncpu; j++)
				s = s sprintf(" %10d", root * (i % 97 + 1) * (j + 1))
			if (kind == "hard")
				s = s sprintf("  PCI-MSIX-0000:3b:00.0 %d-edge      synth%d", i, i)
			print s
		}
	}
	NR == 1 { hdr = $0; ncpu = NF; next }
	{ line[++n] = $0; c = index($0, ":"); if (c > 1 && c < 17) cnt++ }
	END {
		print hdr
		k = total - cnt
		done = 0
		for (i = 1; i <= n; i++) {
			name = substr(line[i], 1, index(line[i], ":") - 1)
			gsub(/ /, "", name)
			# Numeric interrupts come first in the kernel output
			if (!done && name !~ /^[0-9]+$/) { emit(k); done = 1 }
			print line[i]
		}
		if (!done) emit(k)
	}' "$1" > "$1.new"
	mv "$1.new" "$1"
}

if [ "$1" = --real ]; then
	out=$2
	mkdir -p "$out"
	cat /proc/interrupts > "$out/interrupts"
	cat /proc/softirqs > "$out/softirqs"
	inflate "$out/interrupts" "$3" 1 hard
	exit 0
fi

src=$1 out=$2 hard=$3 soft=$4
rm -rf "$out/tests"
mkdir -p "$out/tests"
for n in 1 2 3; do
	cp -a "$src/tests/root$n" "$out/tests/root$n"
	inflate "$out/tests/root$n/proc/interrupts" "$hard" "$n" hard
	inflate "$out/tests/root$n/proc/softirqs" "$soft" "$n" soft
done
