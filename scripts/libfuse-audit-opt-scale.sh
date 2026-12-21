#!/bin/bash
# Option parsing at scale and at the edges: fuse_opt_parse/fuse_parse_cmdline
# in-process, example/hello end to end, the setuid fusermount3 with generated
# -o strings, and fusermount3 against odd fuse.conf files.
#
# args: optional list of stages (lib hello fm conf); default all.
set -u

D=$(cd "$(dirname "$0")" && pwd)
STAGES=${*:-lib hello fm conf}
SUM=$OUT/summary.md
FM=$FUSE_PREFIX/bin/fusermount3
CONF=$FUSE_PREFIX/etc/fuse.conf
LIBDIR=$(pkg-config --variable=libdir fuse3)
M=$OUT/mnt
mkdir -p "$M" "$OUT/log"

SAN=
if nm -D "$LIBDIR"/libfuse3.so* 2> /dev/null | grep -q __asan_init; then
    SAN="-fsanitize=address,undefined"
fi
cc -O2 -g $SAN $(pkg-config --cflags fuse3) "$D/libfuse-audit-opt-scale.c" \
    -o "$OUT/opt-scale" $(pkg-config --libs fuse3) -Wl,-rpath,"$LIBDIR" || exit 1
cc -O2 -g "$D/libfuse-audit-opt-fm.c" -o "$OUT/opt-fm" || exit 1

{
    echo "### option parsing scale ($(uname -r), sanitizer: ${SAN:-none})"
    echo
} > "$SUM"

# Print sanitizer findings from a log, if any, and remember them.
FOUND=0
check_log()
{
    if grep -qE 'ERROR: (AddressSanitizer|LeakSanitizer)|runtime error:' "$1"; then
        FOUND=1
        echo "- **sanitizer report in $(basename "$1")**:" >> "$SUM"
        echo '```' >> "$SUM"
        grep -m3 -E 'ERROR: |runtime error:|SUMMARY:' "$1" >> "$SUM"
        grep -m8 -E '^ +#[0-9]+ ' "$1" >> "$SUM"
        echo '```' >> "$SUM"
    fi
}

unmount_if_mounted()
{
    # A mount whose /dev/fuse fd is gone fails stat(), so ask mountinfo.
    while grep -qF " $M " /proc/self/mountinfo; do
        "$FM" -u "$M" 2> /dev/null || sudo umount -l "$M" || break
    done
}

if [[ " $STAGES " == *" lib "* ]]; then
    echo "#### in-process parsing (seconds, maxrss KB)" >> "$SUM"
    echo >> "$SUM"
    echo "| mode | n | seconds | maxrss KB | rc |" >> "$SUM"
    echo "|---|---|---|---|---|" >> "$SUM"
    for mode in group multi cmdline cmdmulti big esc octal commas addarg addopt addesc; do
        for n in 1000 10000 100000 1000000 10000000; do
            log=$OUT/log/lib-$mode-$n.log
            start=$(date +%s)
            timeout 300 "$OUT/opt-scale" "$mode" "$n" > "$log" 2>&1
            rc=$?
            line=$(grep -E "^$mode $n " "$log" | tail -n 1)
            if [ -n "$line" ]; then
                set -- $line
                echo "| $mode | $n | $3 | $4 | $5 |" >> "$SUM"
            else
                echo "| $mode | $n | (exit $rc after $(( $(date +%s) - start ))s) | | |" >> "$SUM"
            fi
            check_log "$log"
            # Stop growing n once a step takes 30 s or more.
            [ $(( $(date +%s) - start )) -ge 30 ] && break
        done
    done
    log=$OUT/log/lib-edge.log
    "$OUT/opt-scale" edge 0 > "$log" 2>&1
    echo >> "$SUM"
    echo "edge cases: exit $?, $(grep -c '^edge ' "$log") cases" >> "$SUM"
    check_log "$log"
    echo >> "$SUM"
fi

if [[ " $STAGES " == *" hello "* ]]; then
    echo "#### example/hello with n repeated options until mounted" >> "$SUM"
    echo >> "$SUM"
    echo "| option | n | seconds to mount | result |" >> "$SUM"
    echo "|---|---|---|---|" >> "$SUM"
    for opt in -oro -ox-a; do
        for n in 1000 10000 50000 100000; do
            args=()
            for ((i = 0; i < n; i++)); do args+=("$opt"); done
            log=$OUT/log/hello$opt-$n.log
            t0=$(date +%s.%N)
            "$FUSE_BUILD/example/hello" -f "${args[@]}" "$M" > "$log" 2>&1 &
            pid=$!
            res=timeout
            for _ in $(seq 1200); do
                if mountpoint -q "$M"; then res=mounted; break; fi
                if ! kill -0 $pid 2> /dev/null; then res="exited"; break; fi
                sleep 0.1
            done
            t1=$(date +%s.%N)
            unmount_if_mounted
            kill $pid 2> /dev/null
            wait $pid 2> /dev/null
            [ "$res" = exited ] && res="exited: $(head -c 120 "$log" | tr '\n|' '  ')"
            echo "| $opt | $n | $(awk "BEGIN{printf \"%.2f\", $t1 - $t0}") | $res |" >> "$SUM"
            check_log "$log"
        done
    done
    echo >> "$SUM"
fi

if [[ " $STAGES " == *" fm "* ]]; then
    echo "#### setuid fusermount3 with generated -o" >> "$SUM"
    echo >> "$SUM"
    echo "| mode | n | -o bytes | seconds | maxrss KB | exit | got fd | source / type after mount |" >> "$SUM"
    echo "|---|---|---|---|---|---|---|---|" >> "$SUM"
    fm_one()
    {
        local mode=$1 n=$2 log=$OUT/log/fm-$1-$2.log line mi
        "$OUT/opt-fm" "$FM" "$M" "$mode" "$n" > "$log" 2>&1
        line=$(grep -E "^fm " "$log" | tail -n 1)
        mi=$(grep -F " $M " /proc/self/mountinfo | awk '{for(i=1;i<=NF;i++) if($i=="-"){print $(i+1), $(i+2); break}}' | head -c 120)
        unmount_if_mounted
        set -- ${line:-fm - - - - - - -}
        echo "| $2 | $3 | $4 | $5 | $6 | $7 | $8 | ${mi:-} |" >> "$SUM"
        check_log "$log"
    }
    for n in 1000 10000 32000; do fm_one xopts $n; done
    for n in 1000 100000 131000; do fm_one xlong $n; done
    for n in 1000 10000 18000; do fm_one nosuid $n; done
    for n in 100 4000 100000; do fm_one fsname $n; done
    for n in 1000 60000; do fm_one fsesc $n; done
    for n in 1000 40000; do fm_one subesc $n; done
    echo >> "$SUM"
    echo "#### fusermount3 odd -o values" >> "$SUM"
    echo >> "$SUM"
    echo "| -o | exit | stderr | source / type | utab |" >> "$SUM"
    echo "|---|---|---|---|---|" >> "$SUM"
    i=0
    while IFS= read -r o; do
        i=$((i + 1))
        log=$OUT/log/fm-raw-$i.log
        FM_OPTS=$o "$OUT/opt-fm" "$FM" "$M" raw 0 > "$log" 2>&1
        set -- $(grep -E "^fm " "$log" | tail -n 1)
        ex=${7:-?}
        mi=$(grep -F " $M " /proc/self/mountinfo | awk '{for(i=1;i<=NF;i++) if($i=="-"){print $(i+1), $(i+2); break}}' | head -c 120)
        ut=$(grep -F "$M" /run/mount/utab 2> /dev/null | sed 's/.*OPTS=//' | head -c 120)
        unmount_if_mounted
        err=$(grep -v '^fm ' "$log" | head -n 2 | tr '\n|' '  ' | head -c 150)
        echo "| \`$o\` | $ex | $err | ${mi:-} | ${ut:-} |" >> "$SUM"
        check_log "$log"
    done <<'EOF'

,
,,,
=
subtype=
fsname=
x-
fsname=\
subtype=\,
fsname=a\,b
fsname=a\,x-b
subtype=a\,x-b
fsname=a\,x-b,x-c
x-a\,allow_other
fsname=-x
max_read=
blksize=
allow_other
default_permissions,allow_other,x-gvfs-hide
EOF
    echo >> "$SUM"
fi

if [[ " $STAGES " == *" conf "* ]]; then
    echo "#### fusermount3 against odd fuse.conf (mount with -o allow_other)" >> "$SUM"
    echo >> "$SUM"
    echo "| fuse.conf | exit | stderr |" >> "$SUM"
    echo "|---|---|---|" >> "$SUM"
    sudo cp "$CONF" "$OUT/fuse.conf.orig"
    conf_one()
    {
        local name=$1 log=$OUT/log/conf-$1.log
        sudo tee "$CONF" < "$OUT/conf.in" > /dev/null
        FM_OPTS=allow_other "$OUT/opt-fm" "$FM" "$M" raw 0 > "$log" 2>&1
        set -- $(grep -E "^fm " "$log" | tail -n 1)
        unmount_if_mounted
        echo "| $name | ${7:-?} | $(grep -v '^fm ' "$log" | head -n 2 | tr '\n|' '  ' | head -c 160) |" >> "$SUM"
        check_log "$log"
    }
    printf '\0\nuser_allow_other\n' > "$OUT/conf.in"; conf_one nul-line
    printf '\0' > "$OUT/conf.in"; conf_one nul-only
    { printf '%0300d\n' 0; echo user_allow_other; } > "$OUT/conf.in"; conf_one long-line
    { printf '%0254d\n' 0; echo user_allow_other; } > "$OUT/conf.in"; conf_one line-254
    { printf '%0255d\n' 0; echo user_allow_other; } > "$OUT/conf.in"; conf_one line-255
    { printf '%01000d\0\n' 0; echo user_allow_other; } > "$OUT/conf.in"; conf_one long-nul
    printf 'user_allow_other' > "$OUT/conf.in"; conf_one no-newline
    printf '  user_allow_other   # c\n' > "$OUT/conf.in"; conf_one blanks-comment
    printf '#\n \n\t\nuser_allow_other\n' > "$OUT/conf.in"; conf_one blank-lines
    printf 'user_allow_other\nmount_max = 0\n' > "$OUT/conf.in"; conf_one mount-max-0
    printf 'user_allow_other\nmount_max = -1\n' > "$OUT/conf.in"; conf_one mount-max-m1
    printf 'user_allow_other\nmount_max = -2\n' > "$OUT/conf.in"; conf_one mount-max-m2
    printf 'user_allow_other\nmount_max = 99999999999\n' > "$OUT/conf.in"; conf_one mount-max-big
    printf 'user_allow_other\nmount_max = 0x7fffffff\n' > "$OUT/conf.in"; conf_one mount-max-hex
    printf 'user_allow_other\nmount_max =\n' > "$OUT/conf.in"; conf_one mount-max-empty
    printf 'user_allow_other\nservice_open_path =\nservice_open_path = x\nservice_open_path = x y\n' > "$OUT/conf.in"; conf_one sop-bad
    sudo cp "$OUT/fuse.conf.orig" "$CONF"
    echo >> "$SUM"
fi

echo "sanitizer findings: $FOUND" >> "$SUM"
cat "$SUM"
exit 0
