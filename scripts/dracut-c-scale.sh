#!/bin/bash
# dracut C tools at scale: dracut-install, dracut-extractinitrd, dracut-util.
# usage: dracut-c-scale.sh TEST SIZE...
# env:   BUILDS="name=dir ..." (dir holds the binaries), WORK=dir, GEN=dracut-c-gen.py,
#        TMO=seconds per command (default 1800)
# Prints markdown table rows:
# | test | n | case | build | seconds | max RSS (MB) | exit | out lines | out md5 | sanitizer |
set -u
TEST=$1
shift
W=$WORK
mkdir -p "$W/log"
export ASAN_OPTIONS=detect_leaks=0:abort_on_error=0:halt_on_error=1
export UBSAN_OPTIONS=print_stacktrace=1:halt_on_error=0

fp_tree() {
        (cd "$1" 2> /dev/null && find . -mindepth 1 -printf '%y %p %l %s\n' | LC_ALL=C sort) | md5sum | cut -c1-12
}

# run CASE N BUILD DEST CMD... ; DEST is a directory to fingerprint, or - for stdout
run() {
        local case=$1 n=$2 b=$3 dest=$4
        shift 4
        local id="$TEST-$case-$n-$b" ex secs rss lines fp san
        /usr/bin/time -v -o "$W/log/$id.time" timeout -k 10 "${TMO:-1800}" "$@" > "$W/log/$id.out" 2> "$W/log/$id.err"
        ex=$?
        secs=$(awk -F': ' '/Elapsed \(wall clock\)/{n=split($2,a,":"); s=0; for(i=1;i<=n;i++) s=s*60+a[i]; printf "%.2f", s}' "$W/log/$id.time")
        rss=$(awk -F': ' '/Maximum resident/{printf "%.1f", $2/1024}' "$W/log/$id.time")
        lines=$(wc -l < "$W/log/$id.out")
        if [ "$dest" = - ]; then
                fp=$(LC_ALL=C sort "$W/log/$id.out" | md5sum | cut -c1-12)
        else
                fp=$(fp_tree "$dest")
                lines=$(find "$dest" -mindepth 1 2> /dev/null | wc -l)
        fi
        san=$(grep -cE 'ERROR: AddressSanitizer|runtime error:|ERROR: LeakSanitizer' "$W/log/$id.err")
        [ "$san" != 0 ] && grep -m3 -E 'ERROR: AddressSanitizer|runtime error:|SUMMARY' "$W/log/$id.err" | sed 's/^/    /' >&2
        echo "| $TEST | $n | $case | $b | $secs | $rss | $ex | $lines | $fp | $san |"
}

note() {
        echo "- $*" >> "$W/notes.md"
}

builds() {
        for kv in $BUILDS; do echo "$kv"; done
}

fresh() {
        rm -rf "$1"
        mkdir -p "$1"
}

mod_real() {
        local K=/lib/modules/$(uname -r) n
        mapfile -t names < <(find "$K" -name '*.ko*' -printf '%f\n' | sed 's/\.ko.*//' | LC_ALL=C sort -u)
        n=${#names[@]}
        printf '%s\n' "${names[@]}" | awk 'NR % 4 == 0' > "$W/hostonly-names"
        for kv in $(builds); do
                b=${kv%%=*} d=${kv#*=}
                run names-dry "$n" "$b" - "$d/dracut-install" -n -m --kerneldir "$K" --firmwaredirs /lib/firmware "${names[@]}"
                fresh "$W/dest"
                run names "$n" "$b" "$W/dest" "$d/dracut-install" -D "$W/dest" -m --kerneldir "$K" --firmwaredirs /lib/firmware "${names[@]}"
                fresh "$W/dest"
                run eq-kernel "$n" "$b" "$W/dest" "$d/dracut-install" -D "$W/dest" -m --kerneldir "$K" --firmwaredirs /lib/firmware =
                run hostonly-dry "$n" "$b" - env DRACUT_KERNEL_MODALIASES="$W/hostonly-names" "$d/dracut-install" -n -H -m --kerneldir "$K" --firmwaredirs /lib/firmware "${names[@]}"
                run symfilter-dry "$n" "$b" - "$d/dracut-install" -n -m -s '^(blk_|scsi_|usb_)' --kerneldir "$K" --firmwaredirs /lib/firmware "${names[@]}"
                run modalias "$n" "$b" - "$d/dracut-install" --kerneldir "$K" --modalias
                rm -rf "$W/dest"
        done
}

mod_fake() {
        local n root V=6.99.0-fake K
        for n in "$@"; do
                root=$W/fake$n
                K=$root/lib/modules/$V
                rm -rf "$root" "$W/fw$n"
                python3 "$GEN" mods --out "$K/kernel" --count "$n" --firmware 3 --softdep 50 --names "$W/names$n"
                python3 "$GEN" firmware --out "$W/fw$n" --count "$n" --firmware 3
                depmod -b "$root" "$V"
                mapfile -t names < "$W/names$n"
                for kv in $(builds); do
                        b=${kv%%=*} d=${kv#*=}
                        run names-dry "$n" "$b" - "$d/dracut-install" -n -m --kerneldir "$K" --firmwaredirs "$W/empty-fw:$W/fw$n" "${names[@]}"
                        fresh "$W/dest"
                        run names "$n" "$b" "$W/dest" "$d/dracut-install" -D "$W/dest" -m --kerneldir "$K" --firmwaredirs "$W/empty-fw:$W/fw$n" "${names[@]}"
                        run eq-kernel-dry "$n" "$b" - "$d/dracut-install" -n -m --kerneldir "$K" --firmwaredirs "$W/empty-fw:$W/fw$n" =
                        rm -rf "$W/dest"
                done
                rm -rf "$root" "$W/fw$n"
        done
}

# N firmware entries spread over 10 modules; and 10 glob entries per module
# in a directory with N unrelated files
fw() {
        local n root V=6.99.0-fw K
        for n in "$@"; do
                root=$W/fwmods$n
                K=$root/lib/modules/$V
                rm -rf "$root" "$W/fwf$n"
                python3 "$GEN" mods --out "$K/kernel" --count 10 --firmware $((n / 10)) --fwglob 10 --deps 0 --names "$W/fwnames$n"
                python3 "$GEN" firmware --out "$W/fwf$n" --count 10 --firmware $((n / 10)) --fwglob 10 --extra "$n"
                depmod -b "$root" "$V"
                mapfile -t names < "$W/fwnames$n"
                for kv in $(builds); do
                        b=${kv%%=*} d=${kv#*=}
                        run fw-dry "$n" "$b" - "$d/dracut-install" -n -m --kerneldir "$K" --firmwaredirs "$W/e1:$W/e2:$W/fwf$n" "${names[@]}"
                        fresh "$W/dest"
                        run fw "$n" "$b" "$W/dest" "$d/dracut-install" -D "$W/dest" -m --kerneldir "$K" --firmwaredirs "$W/e1:$W/e2:$W/fwf$n" "${names[@]}"
                        rm -rf "$W/dest"
                done
                rm -rf "$root" "$W/fwf$n"
        done
}

files() {
        local n src i dirs
        for n in "$@"; do
                src=$W/src$n
                rm -rf "$src"
                dirs=$(((n + 999) / 1000))
                for ((i = 0; i < dirs; i++)); do mkdir -p "$src/d$i"; done
                (cd "$src" && seq 0 $((n - 1)) | awk -v D="$dirs" '{print "d" ($1 % D) "/f" $1}' | xargs touch)
                for kv in $(builds); do
                        b=${kv%%=*} d=${kv#*=}
                        run all-dry "$n" "$b" - "$d/dracut-install" -n -a "$src/d*/f*"
                        fresh "$W/dest"
                        run all "$n" "$b" "$W/dest" "$d/dracut-install" -D "$W/dest" -a "$src/d*/f*"
                        fresh "$W/dest"
                        mkdir -p "$W/dest/lib/dracut"
                        run all-hostonly "$n" "$b" "$W/dest" "$d/dracut-install" -D "$W/dest" -H -a "$src/d*/f*"
                        rm -rf "$W/dest"
                done
                rm -rf "$src"
        done
}

deep() {
        local n p i
        for n in "$@"; do
                rm -rf "$W/deep"
                p=$W/deep
                for ((i = 0; i < n; i++)); do p=$p/d; done
                mkdir -p "$p"
                touch "$p/file"
                for kv in $(builds); do
                        b=${kv%%=*} d=${kv#*=}
                        fresh "$W/dest"
                        run deep "$n" "$b" "$W/dest" "$d/dracut-install" -D "$W/dest" -a "$p/file"
                        rm -rf "$W/dest"
                done
                rm -rf "$W/deep"
        done
}

# l0 -> l1 -> ... -> lN -> target
symchain() {
        local n c i
        for n in "$@"; do
                c=$W/chain
                rm -rf "$c"
                mkdir -p "$c"
                echo data > "$c/target"
                ln -s target "$c/l$n"
                (cd "$c" && for ((i = n - 1; i >= 0; i--)); do echo "l$((i + 1)) l$i"; done | xargs -n 2 ln -s)
                for kv in $(builds); do
                        b=${kv%%=*} d=${kv#*=}
                        fresh "$W/dest"
                        run chain "$n" "$b" "$W/dest" "$d/dracut-install" -D "$W/dest" -a "$c/l0"
                        rm -rf "$W/dest"
                done
                rm -rf "$c"
        done
}

# N links to one file, N links to those links, N pairs of links pointing at each other
symfan() {
        local n f
        for n in "$@"; do
                f=$W/fan
                rm -rf "$f"
                mkdir -p "$f"
                echo data > "$f/target"
                (cd "$f" && seq 0 $((n - 1)) | awk '{print "target s" $1; print "s" $1 " t" $1; print "b" $1 " a" $1; print "a" $1 " b" $1}' | xargs -n 2 ln -s)
                for kv in $(builds); do
                        b=${kv%%=*} d=${kv#*=}
                        fresh "$W/dest"
                        run fan "$n" "$b" "$W/dest" "$d/dracut-install" -D "$W/dest" -a "$f/*"
                        rm -rf "$W/dest"
                done
                rm -rf "$f"
        done
}

ldd_real() {
        local n
        n=$(find /usr/bin /usr/sbin /usr/lib/x86_64-linux-gnu -maxdepth 1 \( -type f -o -type l \) | wc -l)
        for kv in $(builds); do
                b=${kv%%=*} d=${kv#*=}
                run ldd-dry "$n" "$b" - "$d/dracut-install" -n -l -a '/usr/bin/*' '/usr/sbin/*' '/usr/lib/x86_64-linux-gnu/*.so*'
                run ldd-dry-strace "$n" "$b" - strace -f -qq -c -o "$W/log/strace-$b.txt" "$d/dracut-install" -n -l -a '/usr/bin/*' '/usr/sbin/*' '/usr/lib/x86_64-linux-gnu/*.so*'
                note "strace -c of ldd-dry, $b: $(awk '$NF ~ /^(openat|mmap|munmap|getdents64)$/ {printf "%s=%s ", $NF, $4}' "$W/log/strace-$b.txt")"
                fresh "$W/dest"
                run ldd-usrbin "$n" "$b" "$W/dest" "$d/dracut-install" -D "$W/dest" -l -a '/usr/bin/*'
                rm -rf "$W/dest"
        done
}

# backtrace of the ldd run and the real ELF files that make dracut-install abort on their own
ldd_diag() {
        local f ec b d i n
        command -v gdb > /dev/null || sudo apt-get install -y -q gdb > /dev/null 2>&1
        find /usr/bin /usr/sbin -maxdepth 1 \( -type f -o -type l \) > "$W/ldd-files"
        find /usr/lib/x86_64-linux-gnu -maxdepth 1 -name '*.so*' \( -type f -o -type l \) >> "$W/ldd-files"
        n=$(wc -l < "$W/ldd-files")
        for kv in $(builds); do
                b=${kv%%=*} d=${kv#*=}
                case $b in asan*) continue ;; esac
                gdb -q -batch -ex 'set startup-with-shell off' -ex run -ex bt --args "$d/dracut-install" -n -l -a '/usr/bin/*' '/usr/sbin/*' '/usr/lib/x86_64-linux-gnu/*.so*' > "$W/log/gdb-all-$b.txt" 2>&1 < /dev/null
                note "gdb, ldd-dry of all files, $b:"
                grep -E '^#[0-9]+ |exited|signal' "$W/log/gdb-all-$b.txt" | head -14 | sed 's/^/    /' >> "$W/notes.md"
                : > "$W/ldd-abort-$b"
                while read -r f; do
                        timeout -k 5 30 "$d/dracut-install" -n -l -a "$f" > /dev/null 2> "$W/log/one.err" < /dev/null
                        ec=$?
                        if [ $ec -ge 124 ] || grep -qE 'overflow|AddressSanitizer|runtime error' "$W/log/one.err"; then
                                echo "$ec $f" >> "$W/ldd-abort-$b"
                        fi
                done < "$W/ldd-files"
                echo "| $TEST | $n | one-by-one | $b | - | - | - | $(wc -l < "$W/ldd-abort-$b") | - | - |"
                note "one by one, $b: $(wc -l < "$W/ldd-abort-$b") of $n files abort or crash; first: $(head -10 "$W/ldd-abort-$b" | tr '\n' ';')"
        done
        i=0
        cat "$W"/ldd-abort-* 2> /dev/null | awk '{print $2}' | LC_ALL=C sort -u | head -5 | while read -r f; do
                i=$((i + 1))
                note "file $i: $f: $(readelf -d "$f" 2> /dev/null | grep -oE '\((RPATH|RUNPATH)\).*' | tr '\n' ' ')"
                for kv in $(builds); do
                        b=${kv%%=*} d=${kv#*=}
                        run "one-$i" 1 "$b" - "$d/dracut-install" -n -l -a "$f"
                        case $b in asan*) continue ;; esac
                        if [ "$i" = 1 ]; then
                                gdb -q -batch -ex 'set startup-with-shell off' -ex run -ex bt --args "$d/dracut-install" -n -l -a "$f" > "$W/log/gdb-one-$b.txt" 2>&1 < /dev/null
                                note "gdb, file 1, $b:"
                                grep -E '^#[0-9]+ |exited|signal' "$W/log/gdb-one-$b.txt" | head -14 | sed 's/^/    /' >> "$W/notes.md"
                        fi
                done
        done
}

# synthetic sysroot: N unrelated libraries in each of 10 ld.so.conf dirs
elf() {
        local n r extra=$1
        shift
        for n in "$@"; do
                r=$W/elfroot
                rm -rf "$r"
                # shellcheck disable=SC2086
                python3 "$GEN" elfroot --out "$r" --bins 200 --needed 10 --libs 50 --confdirs 10 --dirlibs "$n" $extra
                for kv in $(builds); do
                        b=${kv%%=*} d=${kv#*=}
                        run elf-dry "$n" "$b" - "$d/dracut-install" -n -l -r "$r" -a '/usr/bin/*'
                        fresh "$W/dest"
                        run elf "$n" "$b" "$W/dest" "$d/dracut-install" -D "$W/dest" -l -r "$r" -a '/usr/bin/*'
                        rm -rf "$W/dest"
                done
                rm -rf "$r"
        done
}

cpio_fmt() {
        case $1 in
                none) cat ;;
                gzip) gzip -c ;;
                zstd) zstd -q -c ;;
                xz) xz --check=crc32 -c ;;
                lz4) lz4 -l -q -c ;;
                lzma) lzma -c ;;
                bzip2) bzip2 -c ;;
                lzo) lzop -c ;;
        esac
}

cpio_test() {
        local n src i dirs fmt img
        for n in "$@"; do
                src=$W/csrc$n
                rm -rf "$src" "$W/early"
                dirs=$(((n + 999) / 1000))
                for ((i = 0; i < dirs; i++)); do mkdir -p "$src/d$i"; done
                python3 -c 'import sys
s, n, d = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
for i in range(n):
    open("%s/d%d/f%d" % (s, i % d, i), "w").write("file %d\n" % i)' "$src" "$n" "$dirs"
                mkdir -p "$W/early/kernel/x86/microcode"
                head -c 100000 /dev/urandom > "$W/early/kernel/x86/microcode/GenuineIntel.bin"
                (cd "$W/early" && find . | LC_ALL=C sort | cpio -o -H newc --quiet > "$W/early.cpio")
                (cd "$src" && find . | LC_ALL=C sort | cpio -o -H newc --quiet > "$W/main.cpio")
                (cd "$W/early" && find . | LC_ALL=C sort) > "$W/expect.list"
                (cd "$src" && find . | LC_ALL=C sort) >> "$W/expect.list"
                note "cpio $n files: early + main member names md5 $(sed 's|^\./||' "$W/expect.list" | LC_ALL=C sort | md5sum | cut -c1-12) ($(wc -l < "$W/expect.list") names incl. .)"
                for fmt in none gzip zstd xz lz4 lzma bzip2 lzo; do
                        img=$W/img-$fmt
                        { cat "$W/early.cpio"; cpio_fmt $fmt < "$W/main.cpio"; } > "$img"
                        for kv in $(builds); do
                                b=${kv%%=*} d=${kv#*=}
                                [ -x "$d/dracut-extractinitrd" ] || continue
                                run "list-$fmt" "$n" "$b" - "$d/dracut-extractinitrd" -l "$img"
                                fresh "$W/out"
                                run "extract-$fmt" "$n" "$b" "$W/out" "$d/dracut-extractinitrd" -D "$W/out" "$img"
                                rm -rf "$W/out"
                        done
                        rm -f "$img"
                done
                rm -rf "$src" "$W/early" "$W/main.cpio" "$W/early.cpio"
        done
}

# member offsets past 4 GiB (sparse file)
cpio_big() {
        local img=$W/big.cpio
        rm -f "$img"
        python3 "$GEN" bigcpio --out "$img" --first 0xFFFFFF00 --small 3
        note "big.cpio: $(ls -ls "$img")"
        for kv in $(builds); do
                b=${kv%%=*} d=${kv#*=}
                [ -x "$d/dracut-extractinitrd" ] || continue
                TMO=600 run big-list 4G "$b" - "$d/dracut-extractinitrd" -l "$img"
        done
        TMO=600 run big-list 4G gnu-cpio - cpio -t --quiet -F "$img"
        rm -f "$img"
        python3 "$GEN" bigcpio --out "$img" --first 0xFFFFFF00 --small 3 --wrap
        for kv in $(builds); do
                b=${kv%%=*} d=${kv#*=}
                [ -x "$d/dracut-extractinitrd" ] || continue
                TMO=120 run wrap-list 4G "$b" - "$d/dracut-extractinitrd" -l "$img"
        done
        TMO=600 run wrap-list 4G gnu-cpio - cpio -t --quiet -F "$img"
        rm -f "$img"
}

# malformed archives (sanitizer build is the interesting one)
cpio_bad() {
        local c
        mkdir -p "$W/bad"
        python3 - "$W/bad" << 'EOF'
import os, sys
d = sys.argv[1]
def hdr(name, size, namesize=None, magic=b"070701"):
    nb = name + b"\0"
    ns = len(nb) if namesize is None else namesize
    return magic + b"".join(b"%08X" % v for v in (1, 0o100644, 0, 0, 1, 0, size, 0, 0, 0, 0, ns, 0))
def pad(b):
    return b + b"\0" * ((-len(b)) % 4)
trailer = pad(hdr(b"TRAILER!!!", 0) + b"TRAILER!!!\0")
ok = pad(pad(hdr(b"a", 3) + b"a\0") + b"xyz")
cases = {
    "trunc-header": ok + hdr(b"b", 1)[:50],
    "trunc-name": ok + hdr(b"bbbb", 1) + b"bb",
    "namesize-0": ok + hdr(b"", 0, namesize=0) + trailer,
    "namesize-huge": ok + hdr(b"b", 0, namesize=0xFFFFFFFF) + b"b\0" + trailer,
    "namesize-4096": ok + pad(hdr(b"b" * 4095, 0) + b"b" * 4095 + b"\0") + trailer,
    "namesize-4097": ok + pad(hdr(b"b" * 4096, 0) + b"b" * 4096 + b"\0") + trailer,
    "name-no-nul": ok + pad(hdr(b"bcd", 0, namesize=3) + b"bcd") + trailer,
    "filesize-past-eof": ok + pad(hdr(b"b", 0xFFFFFFF0) + b"b\0") + b"data",
    "filesize-wrap": ok + pad(hdr(b"b", 0xFFFFFFFF) + b"b\0") + trailer,
    # header of b at 116, its name ends at 228: 228 + filesize == 2**32
    "filesize-loop": ok + pad(hdr(b"b", (1 << 32) - 228) + b"b\0") + trailer,
    "bad-hex": ok + b"070701" + b"ZZZZZZZZ" * 13 + trailer,
    "hex-spaces": ok + b"070701" + b"       1" * 13 + trailer,
    "only-trailer": trailer,
    "trailer-then-junk": ok + trailer + b"JUNKJUNK",
    "trailer-then-zeros": ok + trailer + b"\0" * 100000,
    "trailer-zeros-junk": ok + trailer + b"\0" * 13 + b"Q",
    "empty": b"",
    "magic-only-gzip": ok + trailer + b"\x1f\x8b\x08",
    "crc-magic": ok.replace(b"070701", b"070702") + trailer,
    "short-magic": b"0707",
}
for k, v in cases.items():
    open(os.path.join(d, k), "wb").write(v)
EOF
        for c in "$W"/bad/*; do
                for kv in $(builds); do
                        b=${kv%%=*} d=${kv#*=}
                        [ -x "$d/dracut-extractinitrd" ] || continue
                        TMO=60 run "bad-$(basename "$c")" 1 "$b" - "$d/dracut-extractinitrd" -l "$c"
                done
        done
}

util() {
        local n b d cl
        for kv in $(builds); do
                b=${kv%%=*} d=${kv#*=}
                [ -x "$d/dracut-util" ] || continue
                mkdir -p "$W/ubin-$b"
                ln -sf "$d/dracut-util" "$W/ubin-$b/dracut-getarg"
                ln -sf "$d/dracut-util" "$W/ubin-$b/dracut-getargs"
        done
        for n in "$@"; do
                cl=$(python3 -c '
import sys
n = int(sys.argv[1])
parts = []
i = 0
while sum(len(p) + 1 for p in parts) < n - 64:
    parts.append(["k%d=v%d" % (i, i), "rd.k%d" % i, "q%d=\"a b %d\"" % (i, i), "\"x%d=y z\"" % i][i % 4])
    i += 1
parts += ["root=/dev/target", "rd.debug", "rd.k1=last"]
print(" ".join(parts), end="")' "$n")
                for kv in $(builds); do
                        b=${kv%%=*} d=${kv#*=}
                        [ -x "$d/dracut-util" ] || continue
                        run getarg-root "$n" "$b" - env CMDLINE="$cl" "$W/ubin-$b/dracut-getarg" root
                        run getargs-rdk1 "$n" "$b" - env CMDLINE="$cl" "$W/ubin-$b/dracut-getargs" rd.k1
                        run getarg-missing "$n" "$b" - env CMDLINE="$cl" "$W/ubin-$b/dracut-getarg" nothere
                done
        done
        local i=0
        while IFS= read -r cl; do
                i=$((i + 1))
                for kv in $(builds); do
                        b=${kv%%=*} d=${kv#*=}
                        [ -x "$d/dracut-util" ] || continue
                        run "odd$i-getarg" 0 "$b" - env CMDLINE="$cl" "$W/ubin-$b/dracut-getarg" a
                        run "odd$i-getargs" 0 "$b" - env CMDLINE="$cl" "$W/ubin-$b/dracut-getargs" a
                done
        done << 'EOF'

"
""
a
a=
=a
a="
a=""
"a
"a=b
 a=1
a="x y" "
a=1 "a=2
"a="b" c"
a=1	a=2
a="""""
EOF
}

# binaries whose RUNPATH expands $ORIGIN / $LIB more than once
runpath() {
        local r=$W/rp p i rp
        rm -rf "$r"
        p=$r
        for ((i = 0; i < 20; i++)); do p=$p/long-directory-name-$i; done
        mkdir -p "$p/bin" "$p/b"
        echo 'int foo(void) { return 1; }' > "$r/foo.c"
        echo 'int foo(void); int main(void) { return foo() - 1; }' > "$r/m.c"
        gcc -shared -fPIC -Wl,-soname,libfoo.so.1 -o "$p/b/libfoo.so.1" "$r/foo.c"
        i=0
        while IFS= read -r rp; do
                i=$((i + 1))
                gcc -o "$p/bin/m$i" "$r/m.c" -L"$p/b" -l:libfoo.so.1 -Wl,--enable-new-dtags,-rpath,"$rp"
                note "runpath m$i: '$rp' -> ld.so: $(ldd "$p/bin/m$i" | grep libfoo)"
                for kv in $(builds); do
                        b=${kv%%=*} d=${kv#*=}
                        run "rp$i" 1 "$b" - "$d/dracut-install" -n -l "$p/bin/m$i"
                        grep -q "$p/b/libfoo.so.1" "$W/log/$TEST-rp$i-1-$b.out" || note "runpath m$i $b: libfoo.so.1 not in the output: $(grep -m1 -i error "$W/log/$TEST-rp$i-1-$b.err")"
                        # glibc fills freed blocks with 0xa5 when tcache is off
                        case $b in asan*) continue ;; esac
                        run "rp$i-perturb" 1 "$b" - env GLIBC_TUNABLES=glibc.malloc.tcache_count=0:glibc.malloc.perturb=165 "$d/dracut-install" -n -l "$p/bin/m$i"
                        grep -q "$p/b/libfoo.so.1" "$W/log/$TEST-rp$i-perturb-1-$b.out" || note "runpath m$i perturb $b: libfoo.so.1 not in the output: $(grep -m1 -iE 'error|malloc|free' "$W/log/$TEST-rp$i-perturb-1-$b.err")"
                done
        done << 'EOF2'
$ORIGIN/../b
$ORIGIN/../a:$ORIGIN/../b
${ORIGIN}/../a:${ORIGIN}/../b
$ORIGIN/../$LIB:$ORIGIN/../b
$ORIGIN/x:$ORIGIN/y:$ORIGIN/z:$ORIGIN/../b
${ORIGIN}/../b
$ORI/../b
EOF2
        # real ELF files on the runner with two or more variables in R(UN)PATH
        scanelf -BRF '%r %F' /usr /opt 2> /dev/null | awk '{ r = $1; if (gsub(/\$/, "", r) >= 2) print $2 }' > "$W/rp-real.list"
        note "real ELF files with 2+ variables in R(UN)PATH: $(wc -l < "$W/rp-real.list")"
        head -5 "$W/rp-real.list" | while read -r f; do note "  $f: $(readelf -d "$f" | grep -oE 'R(UN)?PATH.*')"; done
        mapfile -t real < <(head -100 "$W/rp-real.list")
        [ ${#real[@]} -gt 0 ] || return 0
        for kv in $(builds); do
                b=${kv%%=*} d=${kv#*=}
                run rp-real "${#real[@]}" "$b" - "$d/dracut-install" -n -l -a "${real[@]}"
        done
}

# the upstream extractinitrd test of each tree, with that tree's binary
t83() {
        for kv in $(builds); do
                b=${kv%%=*} d=${kv#*=}
                [ -d "$d/test/TEST-83-EXTRACTINITRD" ] || continue
                (cd "$d/test/TEST-83-EXTRACTINITRD" && run t83 1 "$b" - env TESTDIR= V=1 testdir="$d/test" basedir="$d" ./test.sh --all)
                grep -E '^(I|E): ' "$W/log/$TEST-t83-1-$b.out" | tail -3 | sed "s/^/    $b: /" >&2
                note "TEST-83 $b: $(grep -cE '^I: Testing' "$W/log/$TEST-t83-1-$b.out") 'I: Testing' lines, last: $(grep -E '^(I|E): ' "$W/log/$TEST-t83-1-$b.out" | tail -1)"
        done
}

case $TEST in
        t83) t83 ;;
        runpath) runpath ;;
        mod-real) mod_real ;;
        mod-fake) mod_fake "$@" ;;
        fw) fw "$@" ;;
        files) files "$@" ;;
        deep) deep "$@" ;;
        symchain) symchain "$@" ;;
        symfan) symfan "$@" ;;
        ldd) ldd_real ;;
        ldd-diag) ldd_diag ;;
        elf) elf "" "$@" ;;
        elf-missing) elf "--missing 3" "$@" ;;
        elf-runpath) elf "--runpath 5" "$@" ;;
        cpio) cpio_test "$@" ;;
        cpio-big) cpio_big ;;
        cpio-bad) cpio_bad ;;
        util) util "$@" ;;
        *)
                echo "unknown test $TEST" >&2
                exit 2
                ;;
esac
