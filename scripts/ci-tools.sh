#!/bin/bash
# Install pinned release tools on a GitHub Actions runner.
set -euo pipefail

if [ "$#" -eq 0 ]; then
    echo "usage: $0 TOOL [TOOL ...]" >&2
    exit 1
fi

tools="$RUNNER_TEMP/tools"
mkdir -p "$tools"

download() {
    curl --proto '=https' --tlsv1.2 --fail --silent --show-error --location --retry 3 --output "$2" "https://github.com/$1"
    echo "$3  $2" | shasum -a 256 --check
}

for tool in "$@"; do
    case "$tool" in
        xcodegen)
            download yonaskolb/XcodeGen/releases/download/2.49.1/xcodegen.zip "$tools/xcodegen.zip" \
                85a9fc411a8d0c1679093b9cd56f6cc4d6b360758eb8a0819cc730e10730f63b
            unzip -qo "$tools/xcodegen.zip" -d "$tools"
            echo "$tools/xcodegen/bin" >>"$GITHUB_PATH"
            ;;
        sentry-cli)
            mkdir -p "$tools/bin"
            download getsentry/sentry-cli/releases/download/3.8.4/sentry-cli-Darwin-universal "$tools/bin/sentry-cli" \
                b13d1efc827ba06b202e539c44e3ba3633b9b3f028e415de3392f320225ed91b
            chmod +x "$tools/bin/sentry-cli"
            echo "$tools/bin" >>"$GITHUB_PATH"
            ;;
        *)
            echo "error: unknown tool $tool" >&2
            exit 1
            ;;
    esac
done
