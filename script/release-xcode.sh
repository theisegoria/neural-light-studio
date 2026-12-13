#!/bin/bash
# Archive the CLI inside the app. Distribution uses Xcode's signed-in account.
# Xcode notarizes the app and embedded CLI. The surrounding DMG is a transport
# container. Use release.sh --notarize for a separately notarized disk image.
set -euo pipefail
umask 022
usage() {
    cat <<'HELP'
Usage: ./script/release-xcode.sh MODE [--output DIR]
  --local       Archive and package with local ad hoc signatures. No Apple uploads.
  --signed      Let Xcode export a Developer ID app using its signed-in account.
  --notarize    Let Xcode upload the app with its CLI and fetch the stapled result.
  --resume DIR  Resume fetching a previously submitted archive from a run folder.
For --signed and --notarize, set DEVELOPMENT_TEAM to the existing Xcode team ID.
XcodeGen is required for new archives. The default output directory is dist.
Only the app and nested CLI are covered by the Xcode submission.
HELP
}
fail() { printf 'release-xcode: %s\n' "$*" >&2; exit 1; }
mode="${1:-}"
run=
case "$mode" in
    --local|--signed|--notarize) shift ;;
    --resume) [[ $# -eq 2 ]] || fail "Supply the previous run directory."; run="$(cd "$2" && pwd -P)"; shift 2 ;;
    --help|-h) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
esac

root="$(cd "$(dirname "$0")/.." && pwd -P)"
out="$root/dist"
if (( $# )); then
    [[ $# -eq 2 && "$1" = --output && -n "$2" ]] || fail "Expected --output DIR."
    out="$2"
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
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "Expected a three-part app version."
sample="Examples/Sample.$ext"
for file in project.yml Package.swift "$sample" LICENSE NOTICE THIRD_PARTY_NOTICES.md README.md; do
    [[ -s "$root/$file" && ! -L "$root/$file" ]] || fail "Missing or unsafe $file."
done
if [[ "$mode" = --signed || "$mode" = --notarize ]]; then
    [[ "${DEVELOPMENT_TEAM:-}" =~ ^[A-Z0-9]{10}$ ]] || fail "Set DEVELOPMENT_TEAM to the existing Xcode team ID."
fi
stem="$scheme-$version-macOS-arm64"
if [[ "$mode" = --local ]]; then stem="$stem-xcode-local"; fi
if [[ "$mode" = --signed ]]; then stem="$stem-xcode-signed-only"; fi
if [[ "$mode" = --resume ]]; then
    [[ -f "$run/submitted" && -d "$run/$scheme.xcarchive" ]] || fail "This is not a submitted run for $scheme."
    out="$(dirname "$run")"
else
    command -v xcodegen >/dev/null || fail "Install XcodeGen to produce the isolated archive project."
    mkdir -p "$out"
    out="$(cd "$out" && pwd -P)"
fi
image="$out/$stem.dmg"
[[ ! -e "$image" && ! -e "$image.sha256" ]] || fail "Release already exists. Select an empty output directory."
if [[ -z "$run" ]]; then run="$(mktemp -d "$out/$scheme-archive.XXXXXXXX")"; fi
printf 'Archive run: %s\n' "$run"
archive="$run/$scheme.xcarchive"
work="$(mktemp -d "$run/.work.XXXXXXXX")"
cleanup() {
    if [[ "$work" == "$run"/.work.???????? && -d "$work" ]]; then rm -rf -- "$work"; fi
}
trap cleanup EXIT
src="$work/src"
stage="$work/payload"
mkdir -p "$src" "$stage"

if [[ "$mode" != --resume ]]; then
    # Generate the distribution target graph in a source mirror. Avoid changing
    # developer signing settings or regenerating the project's normal checkout.
    for component in Package.swift App Sources Resources Runtime Tests; do
        ditto --noextattr --noqtn "$root/$component" "$src/$component"
    done
    if ! plutil -extract LSApplicationCategoryType raw "$src/App/Info.plist" >/dev/null 2>&1; then
        plutil -insert LSApplicationCategoryType -string public.app-category.developer-tools "$src/App/Info.plist"
    fi
    awk '
        /^    CODE_SIGN_(STYLE|IDENTITY):/ { next }
        /^        product: StudioKit$/ {
            print
            print "      - target: EmbeddedCLI"
            print "        embed: true"
            print "        codeSign: true"
            print "        link: false"
            print "        copy:"
            print "          destination: executables"
            count++
            next
        }
        { print }
        END { if (count != 1) exit 1 }
    ' "$root/project.yml" > "$src/project.yml" || fail "Expected one StudioKit dependency in project.yml."
    cat >> "$src/project.yml" <<SPEC
  EmbeddedCLI:
    type: tool
    platform: macOS
    sources: [Sources/CLI]
    dependencies:
      - package: $scheme
        product: StudioKit
    settings:
      base:
        SKIP_INSTALL: YES
        PRODUCT_NAME: "$cli"
        PRODUCT_BUNDLE_IDENTIFIER: "$identifier.cli"
        GENERATE_INFOPLIST_FILE: YES
        CREATE_INFOPLIST_SECTION_IN_BINARY: YES
SPEC
    (cd "$src" && xcodegen generate --quiet)
    if [[ "$mode" = --local ]]; then
        signing=(CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM=)
    else
        signing=(CODE_SIGN_STYLE=Automatic "DEVELOPMENT_TEAM=$DEVELOPMENT_TEAM" -allowProvisioningUpdates)
    fi
    xcodebuild -quiet -project "$src/$scheme.xcodeproj" -scheme "$scheme" -configuration Release \
        -destination 'generic/platform=macOS' -archivePath "$archive" -derivedDataPath "$work/Xcode" \
        ARCHS=arm64 ENABLE_HARDENED_RUNTIME=YES ENABLE_DEBUG_DYLIB=NO COMPILER_INDEX_STORE_ENABLE=NO \
        "${signing[@]}" archive
fi

archived="$archive/Products/Applications/$name.app"
[[ "$(plutil -extract ApplicationProperties.ApplicationPath raw "$archive/Info.plist")" = "Applications/$name.app" ]] || fail "Expected a single application archive."
[[ -x "$archived/Contents/MacOS/$cli" ]] || fail "Embedded CLI missing."
[[ "$(plutil -extract CFBundleIdentifier raw "$archived/Contents/Info.plist")" = "$identifier" ]] || fail "Archive identifier mismatch."
[[ "$(plutil -extract CFBundleShortVersionString raw "$archived/Contents/Info.plist")" = "$version" ]] || fail "Archive version mismatch."
codesign --verify --deep --strict "$archived"
app="$archived"
if [[ "$mode" = --signed || "$mode" = --notarize ]]; then
    destination=export
    if [[ "$mode" = --notarize ]]; then destination=upload; fi
    cat > "$run/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>method</key><string>developer-id</string>
  <key>destination</key><string>$destination</string>
  <key>signingStyle</key><string>automatic</string>
  <key>teamID</key><string>$DEVELOPMENT_TEAM</string>
</dict></plist>
PLIST
    xcodebuild -exportArchive -archivePath "$archive" -exportOptionsPlist "$run/ExportOptions.plist" \
        -exportPath "$run/export" -allowProvisioningUpdates
    if [[ "$mode" = --notarize ]]; then
        printf '%s\n' "$version" > "$run/submitted"
    else
        app="$run/export/$name.app"
    fi
fi
if [[ "$mode" = --notarize || "$mode" = --resume ]]; then
    printf 'Waiting for Xcode notarization. Resume with %q --resume %q\n' "$0" "$run"
    app="$run/notarized/$name.app"
    for ((attempt=1;attempt<=90;attempt++)); do
        if [[ -d "$app" ]] && xcrun stapler validate -q "$app" >/dev/null 2>&1; then break; fi
        if xcodebuild -exportNotarizedApp -archivePath "$archive" \
            -exportPath "$run/notarized" > "$run/notarization.log" 2>&1; then break; fi
        if (( attempt == 90 )); then
            tail -30 "$run/notarization.log" >&2
            fail "Xcode has not returned a notarized app. Check Organizer and resume the original submission."
        fi
        sleep 30
    done
    xcrun stapler validate "$app"
    spctl --assess --type execute --verbose=2 "$app"
fi

ditto "$app" "$stage/$name.app"
app="$stage/$name.app"
tool="$app/Contents/MacOS/$cli"
[[ -s "$app/Contents/Resources/Assets.car" && -s "$app/Contents/Resources/default.metallib" ]] || fail "Missing app artwork or Metal library."
codesign --verify --deep --strict "$app"
for target in "$app" "$tool"; do
    codesign --verify --strict --verbose=2 "$target"
    details="$(codesign -dv --verbose=4 "$target" 2>&1)"
    grep -Eq 'flags=0x[[:xdigit:]]+\(([^,]*,)*runtime[,)]' <<< "$details"  || fail "Hardened runtime missing in $target."
    if [[ "$mode" != --local ]]; then
        [[ "$details" == *"Authority=Developer ID Application:"* && "$details" == *"Timestamp="* ]] || fail "Expected a timestamped Developer ID Application signature."
    fi
done
lipo -verify_arch arm64 "$app/Contents/MacOS/$name"
lipo -verify_arch arm64 "$tool"

copy_payload() {
    local entry="$1" relative
    [[ -f "$entry" && ! -L "$entry" ]] || fail "Unsafe release input: $entry"
    relative="${entry#"$root"/}"
    mkdir -p "$stage/$(dirname "$relative")"
    install -m 644 "$entry" "$stage/$relative"
}
for item in LICENSE NOTICE THIRD_PARTY_NOTICES.md README.md; do copy_payload "$root/$item"; done
shopt -s nullglob
for item in "$root"/Examples/*."$ext" "$root"/Examples/*.{json,jsonl} \
    "$root"/Runtime/*.{h,hpp,c,cpp,m,mm,metal,swift,md,modulemap} "$root"/Tests/Runtime/*.{c,cpp,m,mm,swift} \
    "$root"/docs/*.{md,json} "$root"/CONTRIBUTING.md "$root"/Resources/IconArtwork/Previews/Default-128.png; do
    if [[ -f "$item" ]]; then copy_payload "$item"; fi
done
shopt -u nullglob
[[ -d "$stage/Runtime" ]] || fail "Missing runtime sources."
ln -s /Applications "$stage/Applications"
cat > "$stage/Read Me.txt" <<GUIDE
$name $version
macOS 27 • Apple silicon

Drag $name.app to Applications. Open $sample from the File menu.
Copy Examples to a writable folder before saving changes.
To run the command-line tool in Terminal, use the copy inside the app.

"/Applications/$name.app/Contents/MacOS/$cli" --help

Runtime contains the portable source files. See docs for formats and limitations.
README.md also includes instructions for building from a source checkout.
GUIDE
if [[ "$mode" = --local ]]; then
    printf '\nLocal ad hoc build. Unsuitable for public distribution.\n' >> "$stage/Read Me.txt"
fi
"$tool" inspect "$stage/$sample" >/dev/null
"$tool" preview "$stage/$sample" >/dev/null
diskutil image create from --format UDZO --volumeName "$name $version" "$stage" "$work/$stem.dmg"
hdiutil verify -quiet "$work/$stem.dmg"
(cd "$work" && shasum -a 256 "$stem.dmg" > "$stem.dmg.sha256")
mv -n "$work/$stem.dmg" "$work/$stem.dmg.sha256" "$out/"
[[ ! -e "$work/$stem.dmg" && ! -e "$work/$stem.dmg.sha256" ]] || fail "Output collision during packaging."
(cd "$out" && shasum -a 256 -c "$stem.dmg.sha256")
printf 'Finished %s\nArchive retained at %s\n' "$image" "$archive"
