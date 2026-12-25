#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mac=$PWD
android=${EINK_TODOS_DIR:-../eink-todos}
revision=db68a25614032036a70c395c2b8b84a52b0d6794
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT

# Exercise the Android client's mandatory feature checks through the JVM CLI.
# Use an isolated copy to preserve the legacy CLI and the developer's checkout.
git -C "$android" archive "$revision" | tar -xf - -C "$fixture"
peer="$fixture/jvm-peer/src/main/kotlin/Peer.kt"
sed -i.bak 's/requireFeatures = false/requireFeatures = true/' "$peer"
grep -q 'requireFeatures = true' "$peer"
swift build --product todos-sync-host
TODOS_MAC_DIR="$mac" TODOS_TEST_HOST="$mac/.build/debug/todos-sync-host" "$fixture/scripts/interop-test.sh"
