#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift build --product todos-sync-host
gradle -p jvm-peer installDist
peer=jvm-peer/build/install/todos-peer/bin/todos-peer
tmp=$(mktemp -d)
.build/debug/todos-sync-host "$tmp" &
pid=$!
trap 'kill "$pid" 2>/dev/null || true; rm -rf "$tmp"' EXIT
for i in {1..100}; do
    [[ -s $tmp/port ]] && break
    kill -0 "$pid"
    sleep .1
done
export TODOS_PAIR_FILE="$tmp/client"
export TODOS_ENDPOINT="wss://127.0.0.1:$(cat "$tmp/port")/"
"$peer" pair < "$tmp/pair"
"$peer" list | grep -q 'Swift seed'
if awk '{printf "%06d\n", ($1 + 1) % 1000000}' "$tmp/pin" | "$peer" pin "$TODOS_ENDPOINT" Pixel-8 2>/dev/null; then
    echo "Incorrect PIN accepted" >&2
    exit 1
fi
"$peer" pin "$TODOS_ENDPOINT" Pixel-8 < "$tmp/pin"
grep -q '"Pixel-8-' "$tmp/devices.json"
if "$peer" pin "$TODOS_ENDPOINT" Replay < "$tmp/pin" 2>/dev/null; then
    echo "Consumed PIN accepted" >&2
    exit 1
fi
unset TODOS_ENDPOINT
id=$("$peer" list | awk '/Swift seed/ {print $1}')
test -n "$id"
"$peer" edit "$id" "Android Swift seed"
"$peer" sync | grep -F 'Android Swift seed Mac'
"$peer" edit "$id" "From Kotlin"
"$peer" sync | grep -F $'true\tFrom Kotlin'
