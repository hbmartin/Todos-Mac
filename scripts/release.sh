#!/bin/bash
# Build, sign, notarize and package Riso Todos for direct download.
# This runs under the Bash 3.2 that ships with macOS.
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: scripts/release.sh VERSION [options]

  VERSION          Version to release, such as 1.1 or 1.1.2
  --draft-release  Create a draft GitHub release with the disk image
  --build          Only build the unsigned archive. Needs no secrets
  --sign           Sign and package the archive that --build produced
  --dry-run        Check the build, signing and packaging without credentials.
                   The result can't be opened or shared

Settings come from the environment or Config/Release.env.
See Config/Release.env.example.
USAGE
}

die() {
    echo "error: $*" >&2
    exit 1
}

step() {
    echo
    echo "==> $*"
}

version=
draft=false
dry_run=false
building=true
signing=true
for argument in "$@"; do
    case "$argument" in
        --draft-release) draft=true ;;
        --dry-run) dry_run=true ;;
        --build) signing=false ;;
        --sign) building=false ;;
        -h | --help)
            usage
            exit 0
            ;;
        -*) die "unknown option $argument" ;;
        *)
            [ -z "$version" ] || die "only one version is allowed"
            version=$argument
            ;;
    esac
done
[ -n "$version" ] || {
    usage >&2
    exit 1
}
[[ $version =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || die "version must look like 1.1 or 1.1.2"
$building || $signing || die "--build and --sign can't be combined"
if $dry_run && { $draft || ! $building || ! $signing; }; then die "--dry-run can't be combined with other options"; fi
if $draft && ! $signing; then die "--draft-release needs a signed build"; fi

# Resolve a relative caller path before changing to the repository root.
if [ -n "${NOTARY_KEY_PATH:-}" ]; then
    case "$NOTARY_KEY_PATH" in
        /*) ;;
        *) NOTARY_KEY_PATH="$PWD/$NOTARY_KEY_PATH" ;;
    esac
fi

cd "$(dirname "$0")/.."

# Expand references once, without evaluating the assignment or reinterpreting
# secrets returned by a substitution. Only explicit $(...) runs shell commands.
expand_value() {
    local _env_rest=$1 _env_result= _env_prefix _env_name _env_command _env_output _env_slashes
    local _env_variable='^\$([A-Za-z_][A-Za-z0-9_]*)|^\$\{([A-Za-z_][A-Za-z0-9_]*)\}'
    while :; do
        # Inspect only literal text outside substitutions. A comment may
        # contain quotes or dollars, and a command may contain literal #s.
        if [ -n "$_env_quote" ]; then
            _env_prefix=${_env_rest%%[\\\$\"]*}
        else
            _env_prefix=${_env_rest%%[\\\$]*}
            if [[ "$_env_prefix" == *[[:space:]]'#'* ]]; then
                _env_prefix=${_env_prefix%%[[:space:]]\#*}
                _env_prefix=${_env_prefix%"${_env_prefix##*[![:space:]]}"}
                _env_result+=$_env_prefix
                break
            fi
        fi
        _env_result+=$_env_prefix
        _env_rest=${_env_rest:${#_env_prefix}}
        case "$_env_rest" in
            "")
                [ -z "$_env_quote" ] || return 1
                break
                ;;
            \"*)
                _env_rest=${_env_rest#?}
                _env_rest=${_env_rest#"${_env_rest%%[![:space:]]*}"}
                [[ -z "$_env_rest" || "$_env_rest" == '#'* ]] || return 1
                break
                ;;
            '\'$'\n'*)
                _env_rest=${_env_rest:2}
                continue
                ;;
            # Bash keeps a backslash before any other character in double quotes.
            '\$'* | '\"'* | '\`'* | '\\'*)
                _env_result+=${_env_rest:1:1}
                _env_rest=${_env_rest:2}
                continue
                ;;
            \\*)
                _env_result+=\\
                _env_rest=${_env_rest#?}
                continue
                ;;
        esac
        _env_rest=${_env_rest#?}
        if [[ "$_env_rest" == '('* ]]; then
            _env_rest=${_env_rest#?}
            _env_command=
            # A quoted, escaped or nested ')' need not close the substitution.
            while :; do
                [[ "$_env_rest" == *')'* ]] || return 1
                _env_command+=${_env_rest%%)*}
                _env_rest=${_env_rest#*)}
                # bash -n accepts a trailing backslash as a line continuation.
                _env_slashes=${_env_command##*[!\\]}
                if [ $((${#_env_slashes} % 2)) -eq 0 ] && /bin/bash -n <<<"$_env_command"; then break; fi
                _env_command+=')'
            done
            _env_output=$(set -e; eval "$_env_command" </dev/null) || return 1
            _env_result+=$_env_output
        elif [[ \$$_env_rest =~ $_env_variable ]]; then
            _env_name=${BASH_REMATCH[1]:-${BASH_REMATCH[2]}}
            [ -n "${!_env_name+x}" ] || return 1
            _env_result+=${!_env_name}
            _env_rest=${_env_rest:${#BASH_REMATCH[0]}-1}
        else
            _env_result+='$'
        fi
    done
    _env_value=$_env_result
}

load_env() {
    local _env_file=$1 _env_line _env_key _env_value _env_quote _env_rest _env_cont _env_export _env_skip
    local _env_re='^[A-Za-z_][A-Za-z0-9_]*$'
    while IFS= read -r _env_line || [ -n "$_env_line" ]; do
        _env_number=$((_env_number + 1))
        _env_line=${_env_line%$'\r'}
        _env_line=${_env_line#"${_env_line%%[![:space:]]*}"}
        _env_export=false
        case "$_env_line" in
            "" | \#*) continue ;;
            export[[:space:]]*)
                _env_export=true
                _env_line=${_env_line#export}
                _env_line=${_env_line#"${_env_line%%[![:space:]]*}"}
                ;;
        esac
        [[ "$_env_line" == *=* ]] || return 1
        _env_key=${_env_line%%=*}
        _env_value=${_env_line#*=}
        _env_key=${_env_key%"${_env_key##*[![:space:]]}"}
        [[ $_env_key =~ $_env_re ]] || return 1
        _env_value=${_env_value#"${_env_value%%[![:space:]]*}"}
        _env_quote=
        case "$_env_value" in
            \"* | \'*)
                _env_quote=${_env_value:0:1}
                _env_value=${_env_value#?}
                while :; do
                    _env_rest=$_env_value
                    # An escaped quote does not close the value.
                    if [ "$_env_quote" = '"' ]; then _env_rest=${_env_rest//\\?/}; fi
                    [[ "$_env_rest" != *"$_env_quote"* ]] || break
                    IFS= read -r _env_cont || [ -n "$_env_cont" ] || return 1
                    _env_number=$((_env_number + 1))
                    _env_cont=${_env_cont%$'\r'}
                    _env_value="${_env_value}"$'\n'"${_env_cont}"
                done
                if [ "$_env_quote" = "'" ]; then
                    _env_rest=${_env_value#*"$_env_quote"}
                    _env_value=${_env_value%%"$_env_quote"*}
                    _env_rest=${_env_rest#"${_env_rest%%[![:space:]]*}"}
                    [[ -z "$_env_rest" || "$_env_rest" == '#'* ]] || return 1
                fi
                ;;
            \#*) _env_value="" ;;
            *)
                _env_value=${_env_value%"${_env_value##*[![:space:]]}"}
                ;;
        esac
        # Never clobber an explicit environment setting with Config/Release.env.
        if [ -z "${!_env_key:-}" ]; then
            _env_skip=false
            case "$_env_key" in
                # Looking up a credential can fail in modes that don't need one.
                SENTRY_AUTH_TOKEN | GH_TOKEN | GITHUB_TOKEN | NOTARY_*)
                    if $dry_run || ! $signing; then _env_skip=true; fi
                    ;;
            esac
            if $_env_skip; then
                _env_value=
            elif [ "$_env_quote" != "'" ]; then
                local _env_home='^~($|/|[[:space:]]+#)'
                if [ -z "$_env_quote" ] && [[ $_env_value =~ $_env_home ]]; then
                    _env_value=$HOME${_env_value#?}
                fi
                expand_value "$_env_value" || return 1
            fi
            printf -v "$_env_key" '%s' "$_env_value" || return 1
            _env_loaded+=" $_env_key "
        fi
        if $_env_export; then
            export "$_env_key" || return 1
            if [[ "$_env_loaded" == *" $_env_key "* ]]; then _env_exports+=" $_env_key"; fi
        fi
    done <"$_env_file"
}
_env_loaded=
_env_exports=
if [ -f Config/Release.env ]; then
    _env_number=0
    # Shell diagnostics can include the entire assignment, including credentials.
    load_env Config/Release.env 2>/dev/null || die "invalid Config/Release.env at line $_env_number"
fi

# Package macros and build tools run during the build. Keep secrets out of
# their environment.
sentry_token=${SENTRY_AUTH_TOKEN:-}
github_token=${GH_TOKEN:-${GITHUB_TOKEN:-}}
notary_profile=${NOTARY_PROFILE:-}
notary_key=${NOTARY_KEY:-}
notary_key_path=${NOTARY_KEY_PATH:-}
notary_key_id=${NOTARY_KEY_ID:-}
notary_issuer_id=${NOTARY_ISSUER_ID:-}
export -n sentry_token github_token notary_profile notary_key notary_key_path notary_key_id notary_issuer_id
unset SENTRY_AUTH_TOKEN GH_TOKEN GITHUB_TOKEN NOTARY_PROFILE NOTARY_KEY NOTARY_KEY_PATH NOTARY_KEY_ID NOTARY_ISSUER_ID
# The file may also export a secret for its own lookups, such as a password
# manager token. Pass on only the exports that Xcode needs to build.
build_env=(env)
for name in $_env_exports; do
    case "$name" in
        DEVELOPER_DIR | TOOLCHAINS | *_PROXY | *_proxy) ;;
        *) build_env+=(-u "$name") ;;
    esac
done

tag="v$version"
commit=$(git rev-parse HEAD)
build=$(git rev-list --count HEAD)
out=build/release
archive="$out/TodosSync.xcarchive"
archive_commit="$archive/source-commit"
app_name="Riso Todos.app"
app="$out/signed/$app_name"
entitlements=App/TodosSync.entitlements
dmg="$out/Riso-Todos-$version.dmg"

step "Checking the setup"
tools="plutil"
if $building; then tools="$tools xcodegen xcodebuild"; fi
if $signing; then tools="$tools codesign ditto hdiutil xattr"; fi
if $signing && ! $dry_run; then tools="$tools jq security sentry-cli spctl xcrun"; fi
if $draft; then tools="$tools gh"; fi
for tool in $tools; do
    command -v "$tool" >/dev/null || die "$tool is not installed"
done
# Version 4 is a different tool that prefers a saved login over the token.
if $signing && ! $dry_run && [[ $(sentry-cli --version) != "sentry-cli 3."* ]]; then
    die "sentry-cli 3 is required. Install getsentry/tools/sentry-cli@3"
fi
require() {
    local setting
    for setting in "$@"; do
        [ -n "${!setting:-}" ] || die "$setting is not set"
    done
}

if $dry_run; then
    # The slashes check that a real DSN survives the build settings.
    SENTRY_DSN="https://dry-run@example.invalid/1"
    identity=-
    timestamp=--timestamp=none
else
    require SENTRY_DSN
    [ -z "$(git status --porcelain)" ] || die "commit or stash your changes first"
    # The build number counts commits, so a partial history would repeat one.
    [ "$(git rev-parse --is-shallow-repository)" = false ] || die "fetch the full history first"
    remote_tag=$(git ls-remote --tags origin "refs/tags/$tag") || die "couldn't check tags on origin"
    [ -z "$remote_tag" ] || die "$tag already exists"
fi

if ! $building; then
    [ -d "$archive" ] || die "run with --build first"
    # Different branches and amended commits can have the same build number.
    cmp -s "$archive_commit" - <<<"$commit" || die "archive does not match HEAD. Run --build again"
fi

if $signing && ! $dry_run; then
    require APPLE_TEAM_ID SENTRY_ORG SENTRY_PROJECT
    [ -n "$sentry_token" ] || die "SENTRY_AUTH_TOKEN is not set"
    if [ -z "$notary_profile" ]; then
        [ -n "$notary_key_id" ] || die "NOTARY_KEY_ID is not set"
        [ -n "$notary_issuer_id" ] || die "NOTARY_ISSUER_ID is not set"
        [ -n "$notary_key" ] || [ -f "$notary_key_path" ] ||
            die "set NOTARY_PROFILE, NOTARY_KEY or NOTARY_KEY_PATH"
    fi
    timestamp=--timestamp
    identity=$(security find-identity -v -p codesigning |
        awk -v team="($APPLE_TEAM_ID)" '/"Developer ID Application: / && index($0, team) && !found { print $2; found = 1 }')
    [ -n "$identity" ] || die "no Developer ID Application certificate for team $APPLE_TEAM_ID in the keychain"
fi

if $draft; then
    [ -n "$(git branch --remotes --contains "$commit")" ] || die "push this commit before drafting a release"
    existing=$(GH_TOKEN="$github_token" gh api --paginate 'repos/{owner}/{repo}/releases' --jq '.[].tag_name') ||
        die "couldn't list GitHub releases"
    if grep -qxF "$tag" <<<"$existing"; then die "a release or draft for $tag already exists"; fi
fi

if $building; then
    step "Generating the Xcode project"
    generated() { cat App/Info.plist "$entitlements"; }
    before=$(generated)
    "${build_env[@]}" xcodegen generate
    [ "$before" = "$(generated)" ] || {
        git --no-pager diff -- App/Info.plist "$entitlements"
        die "XcodeGen changed files in App. Commit them first"
    }
    # A generated project resolves packages again. Start from the tested versions.
    resolved=TodosSync.xcodeproj/project.xcworkspace/xcshareddata/swiftpm
    mkdir -p "$resolved"
    cp Package.resolved "$resolved/Package.resolved"

    step "Building Riso Todos $version ($build)"
    rm -rf "$out"
    mkdir -p "$out"
    # Xcode asks before running package macros, which a script can't answer.
    "${build_env[@]}" xcodebuild archive -quiet \
        -project TodosSync.xcodeproj -scheme TodosSync -configuration Release \
        -destination "generic/platform=macOS" \
        -archivePath "$archive" -derivedDataPath "$out/DerivedData" \
        -skipMacroValidation CODE_SIGNING_ALLOWED=NO \
        "MARKETING_VERSION=$version" "CURRENT_PROJECT_VERSION=$build" "SENTRY_DSN=$SENTRY_DSN"
    printf '%s\n' "$commit" > "$archive_commit"
fi

step "Checking the archive"
built="$archive/Products/Applications/$app_name"
[ -d "$built" ] || die "the archive doesn't contain $app_name"
[ -d "$archive/dSYMs/$app_name.dSYM" ] || die "the archive has no debug symbols for the app"
expect() {
    local actual
    actual=$(plutil -extract "$1" raw -o - "$built/Contents/Info.plist") || die "$1 is missing from Info.plist"
    [ "$actual" = "$2" ] || die "$1 is $actual, expected $2"
}
expect CFBundleShortVersionString "$version"
expect CFBundleVersion "$build"
expect SentryDSN "$SENTRY_DSN"

if ! $signing; then
    step "Finished. The unsigned archive is $archive"
    exit 0
fi

step "Signing the app"
rm -rf "$out/signed" "$out/dmg" "$dmg"
mkdir -p "$out/signed" "$out/dmg"
ditto "$built" "$app"
xattr -cr "$app"
sign() { codesign --force --sign "$identity" "$timestamp" --options runtime "$@"; }
# Sign nested code first because the app's signature covers it.
for subdir in Frameworks Helpers PlugIns XPCServices Library/LoginItems; do
    if [ -d "$app/Contents/$subdir" ]; then
        for nested in "$app/Contents/$subdir/"*; do
            [ -e "$nested" ] || continue
            sign "$nested"
        done
    fi
done
sign --entitlements "$entitlements" "$app"
codesign --verify --deep --strict "$app"
signature=$(codesign --display --verbose=4 "$app" 2>&1)
grep -Eq "^CodeDirectory .*flags=[^ ]*runtime" <<<"$signature" || die "the hardened runtime is off"
signed_entitlements=$(codesign --display --entitlements - --xml "$app" 2>/dev/null)
grep -q "com.apple.security.personal-information.calendars" <<<"$signed_entitlements" ||
    die "the Reminders entitlement is missing"
if grep -q "com.apple.security.get-task-allow" <<<"$signed_entitlements"; then die "the app allows debugging"; fi

if ! $dry_run; then
    grep -q "^Authority=Developer ID Application: " <<<"$signature" || die "the app isn't signed with Developer ID"
    grep -q "^TeamIdentifier=$APPLE_TEAM_ID$" <<<"$signature" || die "the app is signed by another team"
    grep -q "^Timestamp=" <<<"$signature" || die "the app signature has no secure timestamp"

    if [ -n "$notary_profile" ]; then
        notary=(--keychain-profile "$notary_profile")
    else
        if [ -n "$notary_key" ]; then
            private=$(mktemp -d)
            cleanup_private() { rm -rf "$private"; }
            trap cleanup_private EXIT
            trap 'cleanup_private; exit 130' INT
            trap 'cleanup_private; exit 143' TERM
            notary_key_path="$private/AuthKey.p8"
            (umask 077 && printf '%s\n' "$notary_key" >"$notary_key_path")
        fi
        notary=(--key "$notary_key_path" --key-id "$notary_key_id" --issuer "$notary_issuer_id")
    fi
fi

notarize() {
    local response status id
    # notarytool can exit successfully for a rejected submission.
    response=$(xcrun notarytool submit "$1" "${notary[@]}" --wait --timeout 1h --output-format json) || true
    status=$(jq -r '.status // empty' <<<"$response" 2>/dev/null) || true
    [ "$status" != Accepted ] || return 0
    echo "$response" >&2
    id=$(jq -r '.id // empty' <<<"$response" 2>/dev/null) || true
    if [ -n "$id" ]; then xcrun notarytool log "$id" "${notary[@]}" >&2 || true; fi
    die "Apple didn't notarize $(basename "$1")"
}

if ! $dry_run; then
    # Staple the app itself so its first launch works offline.
    step "Notarizing the app"
    rm -f "$out/app.zip"
    ditto -c -k --keepParent "$app" "$out/app.zip"
    notarize "$out/app.zip"
    xcrun stapler staple "$app"
fi

step "Creating the disk image"
ditto "$app" "$out/dmg/$app_name"
ln -s /Applications "$out/dmg/Applications"
attempt=1
while true; do
    rm -f "$dmg"
    if hdiutil create -quiet -volname "Riso Todos" -srcfolder "$out/dmg" -fs HFS+ -format UDZO "$dmg"; then
        break
    fi
    [ "$attempt" -lt 3 ] || die "couldn't create the disk image"
    attempt=$((attempt + 1))
    sleep 3
done

if $dry_run; then
    step "Dry run finished"
    exit 0
fi

step "Notarizing the disk image"
codesign --sign "$identity" "$timestamp" "$dmg"
notarize "$dmg"
xcrun stapler staple "$dmg"

step "Checking Gatekeeper"
xcrun stapler validate "$app"
xcrun stapler validate "$dmg"
spctl --assess --type execute --verbose=2 "$app"
spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg"
shasum -a 256 "$dmg"

step "Uploading debug symbols to Sentry"
SENTRY_AUTH_TOKEN="$sentry_token" sentry-cli debug-files upload --wait \
    --org "$SENTRY_ORG" --project "$SENTRY_PROJECT" "$archive/dSYMs"

if $draft; then
    step "Drafting the GitHub release"
    GH_TOKEN="$github_token" gh release create "$tag" "$dmg" --draft \
        --target "$commit" --title "Riso Todos $version" --generate-notes
    echo "Test the disk image, then publish the draft on GitHub."
else
    step "Finished. The disk image is $dmg"
fi
