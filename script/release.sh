#!/bin/bash
# Build one standalone Apple silicon release. No publishing or credential setup.
set -euo pipefail
umask 022

usage() {
    cat <<'HELP'
Usage: ./script/release.sh MODE [--output DIR] [--identity NAME] [--notary-profile NAME]
  --check       Read package metadata and check the required files. No build.
  --local       Make an ad hoc DMG for local testing. No Apple submissions.
  --signed      Sign with Developer ID. Do not submit for notarization.
  --notarize    Sign, submit the app and DMG to Apple, and staple both tickets.
Developer ID modes accept --identity or DEVELOPER_ID_APPLICATION.
Notarization requires an existing notarytool --notary-profile or NOTARY_PROFILE.
The default output directory is dist. Existing releases are never replaced.
HELP
}
fail() { printf 'release: %s\n' "$*" >&2; exit 1; }
mode="${1:-}"
case "$mode" in
    --check|--local|--signed|--notarize) shift ;;
    --help|-h) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
esac

root="$(cd "$(dirname "$0")/.." && pwd -P)"
out="$root/dist"
identity=""
profile=""
while (( $# )); do
    [[ $# -ge 2 && -n "$2" ]] || fail "Expected a value after $1."
    case "$1" in
        --output) out="$2" ;;
        --identity) identity="$2" ;;
        --notary-profile) profile="$2" ;;
        *) fail "Unexpected argument $1." ;;
    esac
    shift 2
done
if [[ "$mode" = --notarize ]]; then
    profile="${profile:-${NOTARY_PROFILE:-}}"
    [[ -n "$profile" ]] || fail "Supply an existing notarytool keychain profile name."
elif [[ -n "$profile" ]]; then
    fail "--notary-profile requires --notarize."
fi
if [[ "$mode" = --signed || "$mode" = --notarize ]]; then
    identity="${identity:-${DEVELOPER_ID_APPLICATION:-}}"
    [[ -n "$identity" && "$identity" != "-" ]] || fail "Supply a Developer ID Application identity."
elif [[ -n "$identity" ]]; then
    fail "--identity requires --signed or --notarize."
fi

metadata() {
    awk -F '"' -v key="$1" '$1 ~ ("public static let " key " = $") { print $2; exit }' "$root/Sources/Kit/Studio.swift"
}
name="$(metadata name)"
identifier="$(metadata identifier)"
cli="$(metadata cli)"
ext="$(metadata projectExtension)"
scheme="${name// /}"
[[ "$scheme" =~ ^[[:alnum:]]+$ && "$cli" =~ ^[a-z0-9-]+$ && "$ext" =~ ^[a-z0-9]+$ ]] || fail "Invalid product metadata."
[[ "$identifier" =~ ^[A-Za-z0-9.-]+$ ]] || fail "Invalid bundle identifier."
version="$(plutil -extract CFBundleShortVersionString raw "$root/App/Info.plist")"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "Expected a three-part version in App/Info.plist."
project="$root/$scheme.xcodeproj"
sample="Examples/Sample.$ext"
[[ -d "$project" && -d "$root/Runtime" ]] || fail "Missing Xcode project or Runtime directory."
for input in Package.swift "$sample" LICENSE NOTICE THIRD_PARTY_NOTICES.md README.md; do
    [[ -s "$root/$input" && ! -L "$root/$input" ]] || fail "Missing or unsafe $input."
done
printf '%s %s · %s · %s · %s\n' "$name" "$version" "$identifier" "$cli" "$sample"
if [[ "$mode" = --check ]]; then exit 0; fi

mkdir -p "$out"
out="$(cd "$out" && pwd -P)"
suffix=""
case "$mode" in
    --local) suffix="-local" ;;
    --signed) suffix="-signed-only" ;;
esac
file="$scheme-$version-macOS-arm64$suffix.dmg"
[[ ! -e "$out/$file" && ! -e "$out/$file.sha256" ]] || fail "Choose an empty output directory or bump the app version."
work="$(mktemp -d "$out/.release.XXXXXXXX")"
cleanup() {
    # Limit cleanup to this invocation's new, private staging directory.
    if [[ "$work" == "$out"/.release.???????? && -d "$work" ]]; then
        rm -rf -- "$work"
    fi
}
trap cleanup EXIT

stage="$work/payload"
app="$stage/$name.app"
tool="$stage/Command Line/$cli"
image="$work/$file"
mkdir -p "$stage/Command Line" "$stage/Examples" "$stage/Runtime" "$stage/docs"

xcodebuild -quiet -project "$project" -scheme "$scheme" -configuration Release \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "$work/Xcode" \
    CODE_SIGNING_ALLOWED=NO ENABLE_HARDENED_RUNTIME=YES ENABLE_DEBUG_DYLIB=NO \
    COMPILER_INDEX_STORE_ENABLE=NO build
ditto --noextattr --noqtn "$work/Xcode/Build/Products/Release/$name.app" "$app"
embedded="$app/Contents/MacOS/$cli"
[[ -x "$embedded" && ! -L "$embedded" ]] || fail "Missing embedded CLI."
install -m 755 "$embedded" "$tool"
plist="$app/Contents/Info.plist"
[[ "$(plutil -extract CFBundleIdentifier raw "$plist")" = "$identifier" ]] || fail "Unexpected bundle ID."
[[ "$(plutil -extract CFBundleShortVersionString raw "$plist")" = "$version" ]] || fail "Unexpected app version."
[[ "$(plutil -extract LSMinimumSystemVersion raw "$plist")" = 27.* ]] || fail "Expected macOS 27."
executable="$app/Contents/MacOS/$(plutil -extract CFBundleExecutable raw "$plist")"
[[ -x "$executable" && -s "$app/Contents/Resources/default.metallib" ]] || fail "Incomplete app bundle."
[[ -s "$app/Contents/Resources/Assets.car" ]] || fail "Missing app artwork."
# The CLI is signed inside out. Other nested products need their own signing policy.
extra="$(find "$app/Contents" \( -name '*.dylib' -o -name '*.framework' -o -name '*.xpc' -o -name '*.appex' -o -name '*.app' -o -name '*.bundle' \) -print -quit)"
[[ -z "$extra" ]] || fail "Review nested code before signing: $extra"
for binary in "$executable" "$tool"; do
    lipo -verify_arch arm64 "$binary"
    if otool -L "$binary" | tail -n +2 | grep -Eq '^[[:space:]]+(/Users|/opt|/usr/local|/private|/tmp)/'; then
        fail "A runtime dependency points at a local build path."
    fi
done

copy_payload() {
    local source="$1" relative
    [[ -f "$source" && ! -L "$source" ]] || fail "Unexpected release input: $source"
    relative="${source#"$root"/}"
    mkdir -p "$stage/$(dirname "$relative")"
    install -m 644 "$source" "$stage/$relative"
}
# Use explicit public file types. Never archive the working directory or hidden development files.
for entry in LICENSE NOTICE THIRD_PARTY_NOTICES.md README.md; do copy_payload "$root/$entry"; done
shopt -s nullglob
for entry in "$root"/Examples/*."$ext" "$root"/Examples/*.{json,jsonl,nlightcurves} \
    "$root"/Runtime/*.{h,hpp,c,cpp,m,mm,metal,swift,md,modulemap} "$root"/Tests/Runtime/*.{c,cpp,m,mm,swift} \
    "$root"/docs/*.{md,json} "$root"/CONTRIBUTING.md "$root"/Resources/IconArtwork/Previews/Default-128.png; do
    if [[ -f "$entry" ]]; then copy_payload "$entry"; fi
done
shopt -u nullglob
[[ -n "$(find "$stage/Runtime" -type f -print -quit)" ]] || fail "No portable runtime files found."
ln -s /Applications "$stage/Applications"
cat > "$stage/Read Me.txt" <<GUIDE
$name $version
macOS 27 • Apple silicon

Drag $name.app to Applications and open $sample from the File menu.
Copy Examples to a writable folder before saving changes.
The standalone command-line executable is in Command Line. Try "$cli --help".
Runtime contains the portable source files. See docs for formats and limitations.
README.md also includes instructions for building from a source checkout.
GUIDE
if [[ "$mode" = --local ]]; then
    sign_args=(--force --sign - --timestamp=none)
    printf '\nLocal ad hoc build. Unsuitable for public distribution.\n' >> "$stage/Read Me.txt"
else
    sign_args=(--force --sign "$identity" --timestamp)
fi
codesign "${sign_args[@]}" --options runtime --identifier "$identifier.cli" "$tool"
install -m 755 "$tool" "$embedded"
codesign "${sign_args[@]}" --options runtime "$app"
codesign --verify --deep --strict "$app"
cmp "$tool" "$embedded"
for target in "$app" "$tool" "$embedded"; do
    codesign --verify --strict --verbose=2 "$target"
    signature="$(codesign -dv --verbose=4 "$target" 2>&1)"
    [[ "$signature" == *runtime* ]] || fail "Hardened runtime missing."
    if [[ "$mode" != --local ]]; then
        [[ "$signature" == *"Authority=Developer ID Application:"* && "$signature" == *"Timestamp="* ]] || fail "Expected a timestamped Developer ID Application signature."
    fi
done
# Release commands must leave the calling directory untouched.
mkdir "$work/cli-check"
(
    cd "$work/cli-check"
    "$tool" inspect "$stage/$sample" >/dev/null
    "$tool" preview "$stage/$sample" >/dev/null
)
[[ -z "$(ls -A "$work/cli-check")" ]] || fail "Unexpected files created by the installed CLI."

notarize() {
    local artifact="$1" target="$2" result="$work/notarization.json" status
    xcrun notarytool submit "$artifact" --keychain-profile "$profile" --wait --output-format json > "$result"
    status="$(plutil -extract status raw "$result")"
    if [[ "$status" != Accepted ]]; then
        fail "Apple returned $status for submission $(plutil -extract id raw "$result"). Review its notarytool log."
    fi
    xcrun stapler staple "$target"
    xcrun stapler validate "$target"
}
if [[ "$mode" = --notarize ]]; then
    # Give the app its own offline ticket before sealing the containing disk image.
    ditto -c -k --keepParent "$app" "$work/app.zip"
    notarize "$work/app.zip" "$app"
    codesign --verify --deep --strict "$app"
    spctl --assess --type execute --verbose=2 "$app"
fi

diskutil image create from --format UDZO --volumeName "$name $version" "$stage" "$image"
codesign "${sign_args[@]}" --identifier "$identifier.dmg" "$image"
if [[ "$mode" = --notarize ]]; then
    notarize "$image" "$image"
    spctl --assess --type open --context context:primary-signature --verbose=2 "$image"
fi
codesign --verify --strict --verbose=2 "$image"
hdiutil verify -quiet "$image"
(cd "$work" && shasum -a 256 "$file" > "$file.sha256")
mv -n "$image" "$work/$file.sha256" "$out/"
[[ ! -e "$image" && ! -e "$work/$file.sha256" ]] || fail "Output collision during packaging."
(cd "$out" && shasum -a 256 -c "$file.sha256")
printf 'Finished %s\n' "$out/$file"
