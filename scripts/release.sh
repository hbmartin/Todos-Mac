#!/bin/bash
# Build, sign, notarize and package Riso Todos for direct download.
# This runs under the Bash 3.2 that ships with macOS.
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: scripts/release.sh VERSION [--draft-release] [--dry-run]

  VERSION          Version to build, such as 1.1 or 1.1.2
  --draft-release  Create a draft GitHub release with the disk image
  --dry-run        Build and package without signing or uploading anything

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
for argument in "$@"; do
    case "$argument" in
        --draft-release) draft=true ;;
        --dry-run) dry_run=true ;;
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
if $draft && $dry_run; then die "--draft-release and --dry-run can't be combined"; fi

cd "$(dirname "$0")/.."
# shellcheck source=/dev/null
if [ -f Config/Release.env ]; then . Config/Release.env; fi

# Package macros and build tools run during the build. Keep the upload tokens
# out of their environment.
sentry_token=${SENTRY_AUTH_TOKEN:-}
github_token=${GH_TOKEN:-}
unset SENTRY_AUTH_TOKEN GH_TOKEN

tag="v$version"
commit=$(git rev-parse HEAD)
build=$(git rev-list --count HEAD)
out=build/release
archive="$out/TodosSync.xcarchive"
app_name="Riso Todos.app"
dmg="$out/Riso-Todos-$version.dmg"

step "Checking the setup"
tools="xcodegen xcodebuild hdiutil ditto plutil"
if ! $dry_run; then tools="$tools jq sentry-cli codesign security"; fi
if $draft; then tools="$tools gh"; fi
for tool in $tools; do
    command -v "$tool" >/dev/null || die "$tool is not installed"
done

if $dry_run; then
    # The slashes check that a real DSN survives the build settings.
    SENTRY_DSN="https://dry-run@example.invalid/1"
else
    for setting in APPLE_TEAM_ID SENTRY_DSN SENTRY_ORG SENTRY_PROJECT; do
        [ -n "${!setting:-}" ] || die "$setting is not set"
    done
    [ -n "$sentry_token" ] || die "SENTRY_AUTH_TOKEN is not set"
    if [ -n "${NOTARY_PROFILE:-}" ]; then
        notary=(--keychain-profile "$NOTARY_PROFILE")
    else
        for setting in NOTARY_KEY_PATH NOTARY_KEY_ID NOTARY_ISSUER_ID; do
            [ -n "${!setting:-}" ] || die "set NOTARY_PROFILE, or $setting and the other NOTARY_ key settings"
        done
        [ -f "$NOTARY_KEY_PATH" ] || die "NOTARY_KEY_PATH doesn't point to a file"
        notary=(--key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID")
    fi

    [ -z "$(git status --porcelain)" ] || die "commit or stash your changes first"
    # The build number counts commits, so a partial history would repeat one.
    [ "$(git rev-parse --is-shallow-repository)" = false ] || die "fetch the full history first"
    remote_tag=$(git ls-remote --tags origin "refs/tags/$tag") || die "couldn't check tags on origin"
    [ -z "$remote_tag" ] || die "$tag already exists"
    if $draft; then
        [ -n "$(git branch --remotes --contains "$commit")" ] || die "push this commit before drafting a release"
        existing=$(GH_TOKEN="$github_token" gh release list --limit 100 --json tagName --jq '.[].tagName') ||
            die "couldn't list GitHub releases"
        if grep -qxF "$tag" <<<"$existing"; then die "a release or draft for $tag already exists"; fi
    fi

    identity=$(security find-identity -v -p codesigning |
        awk -v team="($APPLE_TEAM_ID)" '/"Developer ID Application: / && index($0, team) && !found { print $2; found = 1 }')
    [ -n "$identity" ] || die "no Developer ID Application certificate for team $APPLE_TEAM_ID in the keychain"
fi

step "Generating the Xcode project"
generated() { cat App/Info.plist App/TodosSync.entitlements; }
before=$(generated)
xcodegen generate
[ "$before" = "$(generated)" ] || {
    git --no-pager diff -- App/Info.plist App/TodosSync.entitlements
    die "XcodeGen changed files in App. Commit them first"
}
# A generated project resolves packages again. Start from the tested versions.
resolved=TodosSync.xcodeproj/project.xcworkspace/xcshareddata/swiftpm
mkdir -p "$resolved"
cp Package.resolved "$resolved/Package.resolved"

step "Building Riso Todos $version ($build)"
rm -rf "$out"
mkdir -p "$out"
if $dry_run; then
    signing=(CODE_SIGNING_ALLOWED=NO)
else
    signing=(CODE_SIGN_STYLE=Manual "CODE_SIGN_IDENTITY=Developer ID Application" "DEVELOPMENT_TEAM=$APPLE_TEAM_ID")
fi
# Xcode asks before running package macros, which a script can't answer.
xcodebuild archive -quiet \
    -project TodosSync.xcodeproj -scheme TodosSync -configuration Release \
    -destination "generic/platform=macOS" \
    -archivePath "$archive" -derivedDataPath "$out/DerivedData" \
    -skipMacroValidation \
    "MARKETING_VERSION=$version" "CURRENT_PROJECT_VERSION=$build" "SENTRY_DSN=$SENTRY_DSN" \
    "${signing[@]}"

app="$archive/Products/Applications/$app_name"
if ! $dry_run; then
    cat >"$out/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>method</key>
	<string>developer-id</string>
	<key>destination</key>
	<string>export</string>
	<key>signingStyle</key>
	<string>manual</string>
	<key>signingCertificate</key>
	<string>Developer ID Application</string>
	<key>teamID</key>
	<string>$APPLE_TEAM_ID</string>
</dict>
</plist>
PLIST
    xcodebuild -exportArchive -quiet -archivePath "$archive" \
        -exportPath "$out/export" -exportOptionsPlist "$out/ExportOptions.plist"
    app="$out/export/$app_name"
fi

step "Checking the app"
[ -d "$app" ] || die "the build didn't produce $app_name"
expect() {
    local actual
    actual=$(plutil -extract "$1" raw -o - "$app/Contents/Info.plist") || die "$1 is missing from Info.plist"
    [ "$actual" = "$2" ] || die "$1 is $actual, expected $2"
}
expect CFBundleShortVersionString "$version"
expect CFBundleVersion "$build"
expect SentryDSN "$SENTRY_DSN"
[ -d "$archive/dSYMs/$app_name.dSYM" ] || die "the archive has no debug symbols for the app"

if ! $dry_run; then
    codesign --verify --deep --strict "$app"
    signature=$(codesign --display --verbose=4 "$app" 2>&1)
    grep -q "^Authority=Developer ID Application: " <<<"$signature" || die "the app isn't signed with Developer ID"
    grep -q "^TeamIdentifier=$APPLE_TEAM_ID$" <<<"$signature" || die "the app is signed by another team"
    grep -Eq "^CodeDirectory .*flags=[^ ]*runtime" <<<"$signature" || die "the hardened runtime is off"
    entitlements=$(codesign --display --entitlements - --xml "$app" 2>/dev/null)
    grep -q "com.apple.security.personal-information.calendars" <<<"$entitlements" ||
        die "the Reminders entitlement is missing"
    if grep -q "com.apple.security.get-task-allow" <<<"$entitlements"; then die "the app allows debugging"; fi

    step "Uploading debug symbols to Sentry"
    SENTRY_AUTH_TOKEN="$sentry_token" sentry-cli debug-files upload --wait \
        --org "$SENTRY_ORG" --project "$SENTRY_PROJECT" "$archive/dSYMs"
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
    ditto -c -k --keepParent "$app" "$out/app.zip"
    notarize "$out/app.zip"
    xcrun stapler staple "$app"
fi

step "Creating the disk image"
staging="$out/dmg"
mkdir -p "$staging"
ditto "$app" "$staging/$app_name"
ln -s /Applications "$staging/Applications"
hdiutil create -quiet -volname "Riso Todos" -srcfolder "$staging" -fs HFS+ -format UDZO "$dmg"

if $dry_run; then
    step "Dry run finished. The unsigned disk image is $dmg"
    exit 0
fi

step "Notarizing the disk image"
codesign --sign "$identity" --timestamp "$dmg"
notarize "$dmg"
xcrun stapler staple "$dmg"

step "Checking Gatekeeper"
spctl --assess --type execute --verbose=2 "$app"
spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg"
shasum -a 256 "$dmg"

if $draft; then
    step "Drafting the GitHub release"
    GH_TOKEN="$github_token" gh release create "$tag" "$dmg" --draft \
        --target "$commit" --title "Riso Todos $version" --generate-notes
    echo "Test the disk image, then publish the draft on GitHub."
else
    step "Finished. The disk image is $dmg"
fi
