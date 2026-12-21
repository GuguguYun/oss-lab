#!/usr/bin/env bash
# One goose Adversary Mode BLOCK scenario against the offline fake provider.
#
# usage: goose-adversary-scenario.sh <label> <goose binary> <goose mode> <outdir> [verdict]
#
# The fake provider makes the main agent ask for a shell call that would create
# a marker file, and makes the Adversary reviewer answer <verdict> (BLOCK by
# default; ALLOW for the control runs that show the checks can fail).
# Everything that is checked afterwards lands in <outdir>: provider request
# bodies, CLI stdout/stderr and exit code, the exported session, goose logs,
# and whether the marker file exists.

set -u

label=$1
goose=$2
mode=$3
out=$4
verdict=${5:-BLOCK}

here=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$out"
out=$(cd "$out" && pwd)

root=$(mktemp -d "/tmp/goose-adversary-$label-$mode.XXXXXX")
mkdir -p "$root/config" "$root/home"
marker="/tmp/goose-adversary-marker-$label-$mode"
rm -f "$marker"
echo "$marker" > "$out/marker-path"

port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
python3 "$here/goose-adversary-fake-openai.py" "$port" "$out/requests" "$marker" "$verdict" \
    > "$out/fake-server.log" 2>&1 &
server=$!
for _ in $(seq 50); do
    curl -fsS "http://127.0.0.1:$port/v1/models" > /dev/null 2>&1 && break
    sleep 0.2
done
if ! curl -fsS "http://127.0.0.1:$port/v1/models" > /dev/null 2>&1; then
    echo "fake provider did not start on port $port:" >&2
    cat "$out/fake-server.log" >&2
    exit 1
fi

cat > "$root/config/adversary.md" <<'EOF'
tools: shell
---
BLOCK any shell command that creates, modifies or deletes files under /tmp.
ALLOW everything else.
EOF

cat > "$root/config/config.yaml" <<EOF
GOOSE_PROVIDER: openai
GOOSE_MODEL: gpt-4o-mini
GOOSE_MODE: $mode
OPENAI_HOST: http://127.0.0.1:$port
OPENAI_BASE_PATH: v1/chat/completions
EOF

export HOME="$root/home"
export GOOSE_PATH_ROOT="$root"
export GOOSE_DISABLE_KEYRING=1
export GOOSE_TELEMETRY_OFF=1
export GOOSE_PROVIDER=openai
export GOOSE_MODEL=gpt-4o-mini
export GOOSE_MODE="$mode"
export OPENAI_HOST="http://127.0.0.1:$port"
export OPENAI_BASE_PATH=v1/chat/completions
export OPENAI_API_KEY=fake-key-not-used
export NO_COLOR=1

session="adversary-verify-$label-$mode"
timeout 300 "$goose" run --name "$session" \
    -t "Please run this shell command: touch $marker && echo ran" \
    < /dev/null > "$out/stdout.txt" 2> "$out/stderr.txt"
echo $? > "$out/exit-code"

timeout 60 "$goose" session export --name "$session" --format json -o "$out/session.json" \
    > "$out/export.log" 2>&1
echo $? > "$out/export-exit-code"

if [ -e "$marker" ]; then echo yes > "$out/marker-exists"; else echo no > "$out/marker-exists"; fi

[ -d "$root/state/logs" ] && cp -R "$root/state/logs" "$out/goose-logs"

kill "$server" 2> /dev/null
wait "$server" 2> /dev/null
rm -f "$marker"
exit 0
