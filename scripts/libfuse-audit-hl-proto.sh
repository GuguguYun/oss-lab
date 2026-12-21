#!/bin/bash
# Run libfuse-audit-hl-proto.c (lib/fuse.c driven over a socket pair, no
# mount) for the selected parts.
#
# args: parts, any of: bugs thrash readdir deep   (default: all)
# env:  HL_THRASH_PEAKS (default "262144 1048576"), HL_THRASH_ITERS (200)
#       HL_RD_SIZES     (default "10000 30000 100000 300000")
#       HL_DEPTHS       (default "100 1000 4000 10000")
set -u

parts=${*:-bugs thrash readdir deep}
here=$(cd "$(dirname "$0")" && pwd)
P=$OUT/proto
san="-fsanitize=address,undefined"
[ "${NO_SAN:-}" = 1 ] && san=
# shellcheck disable=SC2046,SC2086
cc -O2 -g $san -Wall $(pkg-config --cflags fuse3) "$here/libfuse-audit-hl-proto.c" \
    -o "$P" $(pkg-config --libs fuse3) \
    -Wl,-rpath,"$(pkg-config --variable=libdir fuse3)" || exit 1

S=$OUT/summary.md
echo "### lib/fuse.c over a socket pair ($(git -C "$FUSE_SRC" log -1 --format=%h), sanitizer: ${san:-none})" > "$S"
fail=0

# run NAME TIMEOUT CMD... : output to $OUT/NAME.log, prints exit code
run()
{
    local name=$1 tmo=$2
    shift 2
    timeout "$tmo" "$@" > "$OUT/$name.log" 2>&1
    echo $?
}

for part in $parts; do
    case $part in
    bugs)
        echo >> "$S"; echo "#### bugs" >> "$S"; echo >> "$S"
        for t in dotdot dotdot-unlinked rename-self link-self; do
            rc=$(run "bug-$t" 30 "$P" "$t")
            what=ok
            grep -q 'HANG' "$OUT/bug-$t.log" && what=HANG
            grep -q 'ERROR: AddressSanitizer' "$OUT/bug-$t.log" &&
                what="ASan: $(grep -m1 -o 'AddressSanitizer: [A-Za-z-]*' "$OUT/bug-$t.log")"
            [ "$rc" = 139 ] && what="SIGSEGV"
            {
                echo "- **$t**: exit $rc, $what"
                echo '  ```'
                grep -v '^ *$' "$OUT/bug-$t.log" | grep -E -m12 'LOOKUP|RMDIR|RENAME|LINK|HANG|ERROR|SEGV|#[0-3] ' | sed 's/^/  /'
                echo '  ```'
            } >> "$S"
        done
        ;;
    thrash)
        echo >> "$S"; echo "#### node tables: one LOOKUP+FORGET at each node count" >> "$S"
        for peak in ${HL_THRASH_PEAKS:-262144 1048576}; do
            rc=$(run "thrash-$peak" 900 "$P" thrash "$peak" "${HL_THRASH_ITERS:-200}")
            { echo; echo "peak $peak nodes (exit $rc):"; echo; grep -E '^\||^grow' "$OUT/thrash-$peak.log"; } >> "$S"
            [ "$rc" = 0 ] || fail=1
        done
        ;;
    readdir)
        {
            echo; echo "#### readdir of N entries (seconds for the whole listing)"; echo
            echo "| mode | N | request size | entries | requests | seconds |"
            echo "|---|---|---|---|---|---|"
        } >> "$S"
        for n in ${HL_RD_SIZES:-10000 30000 100000 300000}; do
            for offs in 1 0; do
                rc=$(run "readdir-$n-$offs" 900 "$P" readdir "$n" 4096 "$offs")
                grep -E '^\|' "$OUT/readdir-$n-$offs.log" >> "$S" ||
                    echo "| offs=$offs | $n | 4096 | - | - | exit $rc (timeout 900 = 124) |" >> "$S"
            done
        done
        for offs in 1 0; do
            rc=$(run "readdir-1000000-$offs-big" 900 "$P" readdir 1000000 131072 "$offs")
            grep -E '^\|' "$OUT/readdir-1000000-$offs-big.log" >> "$S" ||
                echo "| offs=$offs | 1000000 | 131072 | - | - | exit $rc |" >> "$S"
        done
        ;;
    deep)
        {
            echo; echo "#### deep paths: GETATTR on a node DEPTH levels down"; echo
            echo "| depth | seconds for the DEPTH LOOKUPs | us per GETATTR |"
            echo "|---|---|---|"
        } >> "$S"
        for d in ${HL_DEPTHS:-100 1000 4000 10000}; do
            rc=$(run "deep-$d" 600 "$P" deep "$d" 10000)
            grep -E '^\|' "$OUT/deep-$d.log" >> "$S" || echo "| $d | exit $rc | |" >> "$S"
        done
        ;;
    esac
done

if grep -l -E 'ERROR: (Address|Leak)Sanitizer|runtime error' "$OUT"/{thrash,readdir,deep}-*.log 2>/dev/null; then
    echo "sanitizer report outside the bug part" >> "$S"; fail=1
fi
cat "$S"
exit $fail
