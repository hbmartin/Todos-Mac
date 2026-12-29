#!/bin/bash
# Tests scripts/release-env.sh. Run it with the Bash that runs releases, which
# is /bin/bash on macOS.
set -euo pipefail

cd "$(dirname "$0")/.."
. scripts/release-env.sh

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failures=0
count=0

# load MODE CONTENT NAME... prints "NAME=value" for each name, or the failure.
# MODE is full, draft, build or dry-run. The file is read in a subshell, so
# one case can't change the next.
load() {
    local mode=$1 content=$2
    shift 2
    printf '%s' "$content" >"$work/Release.env"
    (
        dry_run=false signing=true draft=false
        case "$mode" in
            draft) draft=true ;;
            build) signing=false ;;
            dry-run) dry_run=true ;;
        esac
        _env_loaded=
        _env_exports=
        if load_env "$work/Release.env" 2>"$work/stderr"; then
            for name in "$@"; do
                if [ "$name" = exports ]; then
                    echo "exports=${_env_exports# }"
                else
                    echo "$name=${!name-<unset>}"
                fi
            done
        else
            echo "error at $(env_error)"
        fi
    )
}

# check DESCRIPTION EXPECTED MODE CONTENT NAME...
check() {
    local description=$1 expected=$2 actual
    shift 2
    count=$((count + 1))
    actual=$(load "$@")
    if [ "$actual" != "$expected" ]; then
        failures=$((failures + 1))
        printf 'FAIL %s\n  expected: %s\n  actual:   %s\n' "$description" "$expected" "$actual"
    fi
}

unset A B C TOKEN SENTRY_AUTH_TOKEN GH_TOKEN GITHUB_TOKEN NOTARY_PROFILE NOTARY_KEY

check "plain value" "A=one" full 'A=one' A
check "spaces around the value" "A=one two" full 'A =  one two  ' A
check "trailing comment" "A=one" full 'A=one # note' A
check "hash inside a word" "A=one#two" full 'A=one#two' A
check "comment and blank lines" "A=one" full $'# note\n\n  A=one\n' A
check "empty value" "A=" full 'A=' A
check "comment as the value" "A=" full 'A= # nothing' A
check "no final newline" $'A=one\nB=two' full $'A=one\nB=two' A B
check "CRLF line endings" $'A=one\nB=two' full $'A=one\r\nB="two"\r\n' A B
check "double quotes" "A=one  two # kept" full 'A="one  two # kept"' A
check "comment after double quotes" "A=one" full 'A="one" # note' A
check "single quotes are literal" 'A=$HOME $(id) \n' full "A='\$HOME \$(id) \\n'" A
check "escapes in double quotes" 'A=say "hi" $5 `x` \ \n' full 'A="say \"hi\" \$5 \`x\` \\ \n"' A
check "multi-line double quotes" $'A=one\ntwo' full $'A="one\ntwo"\nB=x' A
check "multi-line single quotes" $'A=one\ntwo\nB=x' full $'A=\'one\ntwo\'\nB=x' A B
check "line continuation in double quotes" "A=onetwo" full $'A="one\\\ntwo"' A
check "tilde" "A=$HOME/keys" full 'A=~/keys' A
check "tilde alone" "A=$HOME" full 'A=~' A
check "tilde in quotes is literal" 'A=~/keys' full 'A="~/keys"' A
check "export is recorded" $'A=one\nexports=A' full 'export A=one' A exports
check "plain values are not exports" $'A=one\nexports=' full 'A=one' A exports

check "variable" $'A=one\nB=one-two' full $'A=one\nB=$A-two' A B
check "variable in braces" $'A=one\nB=onetwo' full $'A=one\nB=${A}two' A B
check "variable in double quotes" $'A=one\nB=<one>' full $'A=one\nB="<$A>"' A B
check "a value is expanded once" 'B=$A' full $'A=\'$A\'\nB=$A' B
check "literal dollar" 'A=5$ and $5' full 'A="5$ and $5"' A
check "unset variable" 'error at line 1: a $NAME is not set. Use single quotes for a literal $' full 'A=$MISSING_SETTING' A
check "unsupported expansion" 'error at line 2: only ${NAME} is supported. Use single quotes for a literal ${' full $'B=x\nA=${B:-default}' A

check "command" "A=token" full 'A=$(printf token)' A
check "command in double quotes" "A=a token b" full 'A="a $(printf token) b"' A
check "command with a quoted parenthesis" "A=a)b" full 'A=$(printf "a)b")' A
check "command with an escaped parenthesis" "A=a)b" full 'A=$(printf a\)b)' A
check "nested command" "A=token" full 'A=$(printf "$(printf token)")' A
check "subshell in a command" "A=token" full 'A=$( (printf token) )' A
check "command sees earlier values" "B=one" full $'A=one\nB=$(printf "$A")' B
check "command output is not expanded again" 'A=$HOME $(id)' full "A=\$(printf '%s' '\$HOME \$(id)')" A
check "command has no input" "A=" full 'A=$(cat)' A
failed='a $(...) command failed. Run it in a terminal to see why'
check "failing command" "error at line 2: $failed" full $'B=x\nA=$(false)' A
check "command that fails before it prints" "error at line 1: $failed" full 'A=$(false; printf later)' A
check "unclosed command" 'error at line 1: a $( has no closing )' full 'A=$(printf token' A

check "missing equals sign" "error at line 2" full $'A=one\nnot an assignment' A
check "invalid name" "error at line 1" full '1A=one' A
check "unclosed double quote" "error at line 2" full $'B=x\nA="one' A
check "unclosed single quote" "error at line 1" full "A='one" A
check "text after a closing quote" "error at line 1" full 'A="one" two' A

A=caller check "the environment wins" "A=caller" full 'A=file' A
A=caller check "no command runs for a set value" "A=caller" full 'A=$(false)' A
A= check "an empty environment value is replaced" "A=file" full 'A=file' A

secrets=$'SENTRY_AUTH_TOKEN=$(false)\nNOTARY_KEY=$(false)\nNOTARY_PROFILE=$(false)\nA=$(printf token)'
check "dry run skips credential lookups" $'SENTRY_AUTH_TOKEN=\nNOTARY_KEY=\nA=token' dry-run "$secrets" SENTRY_AUTH_TOKEN NOTARY_KEY A
check "build skips credential lookups" $'SENTRY_AUTH_TOKEN=\nNOTARY_KEY=\nA=token' build "$secrets" SENTRY_AUTH_TOKEN NOTARY_KEY A
check "a release runs credential lookups" "error at line 1: $failed" full "$secrets" A
check "a release reads credentials" "SENTRY_AUTH_TOKEN=token" full 'SENTRY_AUTH_TOKEN=$(printf token)' SENTRY_AUTH_TOKEN
github=$'GH_TOKEN=$(false)\nGITHUB_TOKEN=$(false)\nA=one'
check "only a draft release looks up the GitHub token" $'GH_TOKEN=\nA=one' full "$github" GH_TOKEN A
check "dry run skips the GitHub token" $'GITHUB_TOKEN=\nA=one' dry-run "$github" GITHUB_TOKEN A
check "a draft release looks up the GitHub token" "error at line 1: $failed" draft "$github" A
check "a draft release reads the GitHub token" "GH_TOKEN=token" draft 'GH_TOKEN=$(printf token)' GH_TOKEN

check "reserved reason cannot replace the diagnostic" 'error at line 1: the _env_ prefix is reserved' full $'_env_reason=CANARY\nbadline' A
check "reserved line number" 'error at line 1: the _env_ prefix is reserved' full 'export _env_number=CANARY' A
check "backticks remain literal" 'A=`printf token`' full 'A=`printf token`' A
check "outer command supplies the status" 'A=' full 'A=$(printf "%s" "$(false)")' A

# A failure must not print the line. It can hold a credential.
load full $'TOKEN=hunter2-$MISSING_SETTING\nB="hunter2' TOKEN >"$work/stdout"
count=$((count + 1))
if grep -q hunter2 "$work/stdout"; then
    failures=$((failures + 1))
    echo "FAIL a failure prints text from the file"
fi

echo "$((count - failures)) of $count release settings checks passed"
[ "$failures" -eq 0 ]
