#!/bin/bash
# Time ausearch / aureport / aulast / libauparse on synthetic logs.
#
#   BUILDS="base=<dir> head=<dir> ubuntu=<dir>" WORK=<dir> GEN=<gen-log.py> \
#     scale.sh <scenario> <size>...
#
# Each <dir> has bin/{ausearch,aureport,aulast,auparse-walk}.  Prints one
# markdown table row per command and build.  TIMEOUT (seconds, default 900)
# caps each command.  CMDS limits the command set (space separated names).
set -u
scenario=$1
shift
TIMEOUT=${TIMEOUT:-900}
mkdir -p "$WORK/log" "$WORK/logs"
SUMMARIZE=$(dirname "$0")/summarize.py
slow=()

# name|command line ({L} is the log file)
all_cmds=(
	"ausearch|ausearch -if {L}"
	"ausearch-i|ausearch -if {L} -i"
	"ausearch-text|ausearch -if {L} --format text"
	"ausearch-csv|ausearch -if {L} --format csv"
	"ausearch-raw|ausearch -if {L} --raw"
	"ausearch-k|ausearch -if {L} -k k1"
	"aureport|aureport -if {L}"
	"aureport-f-i|aureport -if {L} -f -i"
	"aulast|aulast -f {L}"
	"auparse|auparse-walk {L}"
	"auparse-i|auparse-walk -i {L}"
)

gen_args() {
	local n=$1
	case $scenario in
	# fixed log size, events per second of log time varies
	rate) echo "--events 200000 --rate $n" ;;
	# fixed rate, log size varies
	size) echo "--events $n --rate 2000" ;;
	# one standalone BPF record (no EOE) per second of log time
	orphan) echo "--events 200000 --rate $n --orphan-every 1" ;;
	# many distinct uids, enriched format
	uids) echo "--events 200000 --rate 1000 --uids $n --enriched" ;;
	# many PATH records per event
	paths) echo "--events 20000 --rate 1000 --records $n" ;;
	# raw (not enriched) log, n distinct uids, so -i has to ask NSS
	interp) echo "--events 20000 --rate 1000 --uids $n" ;;
	# raw log from another host: n uids that have no account here
	remote) echo "--events 20000 --rate 1000 --uids $n --uid-base 50000" ;;
	# aggregated from 3 nodes, lines shuffled within 20000 line blocks
	shuffle) echo "--events 100000 --rate $n --nodes 3 --shuffle 20000 --user-every 5 --orphan-every 0.3" ;;
	# mixed: user events, orphans, enriched
	mixed) echo "--events $n --rate 5000 --user-every 3 --orphan-every 0.5 --enriched" ;;
	*) echo "unknown scenario $scenario" >&2; exit 2 ;;
	esac
}

for n in "$@"; do
	L=$WORK/logs/$scenario-$n.log
	python3 "$GEN" $(gen_args "$n") --out "$L"
	size=$(du -m "$L" | cut -f1)
	lines=$(wc -l < "$L")
	for entry in "${all_cmds[@]}"; do
		name=${entry%%|*}
		cmd=${entry#*|}
		if [ -n "${CMDS:-}" ] && ! [[ " $CMDS " == *" $name "* ]]; then
			continue
		fi
		for b in $BUILDS; do
			bn=${b%%=*}
			dir=${b#*=}
			prog=${cmd%% *}
			[ -x "$dir/bin/$prog" ] || continue
			# once a command times out, skip it for the larger sizes
			if [[ " ${slow[*]:-} " == *" $name-$bn "* ]]; then
				echo "| $scenario | $n | $name | $bn | skipped (timed out at a smaller size) | | | | | | |"
				continue
			fi
			line=${cmd//\{L\}/$L}
			line="$dir/bin/$line"
			tag=$scenario-$n-$name-$bn
			/usr/bin/time -f "%e %M" -o "$WORK/log/$tag.time" \
				timeout -s KILL "$TIMEOUT" $line 2> "$WORK/log/$tag.err" |
				python3 "$SUMMARIZE" "$WORK/log/$tag.out" > "$WORK/log/$tag.sum"
			rc=${PIPESTATUS[0]}
			read -r secs rss < <(tail -1 "$WORK/log/$tag.time")
			rss=${rss:-0}
			if [ $rc = 137 ] || [ $rc = 124 ]; then
				secs=">$TIMEOUT"
				slow+=("$name-$bn")
			fi
			read -r olines sum < "$WORK/log/$tag.sum"
			elines=$(wc -l < "$WORK/log/$tag.err")
			san=$(grep -c -E 'ERROR: AddressSanitizer|runtime error:' "$WORK/log/$tag.err")
			echo "| $scenario | $n ($size MB, $lines lines) | $name | $bn | $secs | $((rss / 1024)) | $rc | $olines | $sum | $elines | $san |"
		done
	done
	rm -f "$L"
done
