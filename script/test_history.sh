#!/bin/bash
# Work only in private temporary storage. An optional second executable tests
# the previous reader against both ordinary and history-bearing documents.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
shasum -a 256 -c --quiet script/studio-project-1.0.sha256
name="$(awk -F'"' '/let cli =/{print $2; exit}' Sources/Kit/Studio.swift)"
ext="$(awk -F'"' '/let projectExtension =/{print $2; exit}' Sources/Kit/Studio.swift)"
if [[ $# -ge 1 ]]; then cli="$1"; else
    swift build -j 3 --product "$name"
    cli="$(swift build --show-bin-path)/$name"
fi
mkdir -p build
dir="$(mktemp -d "$PWD/build/history.XXXXXXXX")"
cleanup() {
    if [[ "$dir" == "$PWD"/build/history.???????? && -d "$dir" ]]; then rm -rf -- "$dir"; fi
}
trap cleanup EXIT
source_file="Examples/Sample.$ext"
current="$dir/Working.$ext"
modified="$dir/Changed.$ext"
sed -E 's/^  "name" : "[^"]*"/  "name" : "History fixture"/' "$source_file" > "$modified"
grep -q '"History fixture"' "$modified"
run() { "$cli" history "$@" >"$dir/result.json"; }
reject() {
    if "$cli" history "$@" > "$dir/extra" 2>&1; then
        echo "Unexpected success in history $1." >&2
        exit 1
    fi
}
run init "$source_file" --out "$current"
grep -q '"enabled" : true' "$dir/result.json"
cp "$current" "$dir/unchanged"
reject init "$source_file" --out "$current"
reject undo "$current"
reject budget "$current" --bytes 1
reject apply "$current" --from "$modified" --op Rename --op Other
reject redo "$current" --unused 1
cmp "$current" "$dir/unchanged"
run apply "$current" --from "$modified" --op Rename
run list "$current"
grep -q '"op" : "Rename"' "$dir/result.json"

# Commands that consume a project must agree with the history reader.
# Change only the visible project name, leaving the saved undo state intact.
"$cli" inspect "$modified" > "$dir/plain.json"
"$cli" inspect "$current" > "$dir/saved.json"
cmp "$dir/plain.json" "$dir/saved.json"
conflict="$dir/Conflict.$ext"
sed 's/^  "name" : "History fixture"/  "name" : "Conflicting name"/' "$current" > "$conflict"
grep -q '^  "name" : "Conflicting name"' "$conflict"
cp "$conflict" "$dir/conflict-original"
for command in inspect preview; do
    if "$cli" "$command" "$conflict" > "$dir/output" 2> "$dir/error"; then
        echo "$command accepted a project whose visible name disagreed with its history." >&2
        exit 1
    else
        test "$?" -eq 1
    fi
    test ! -s "$dir/output"
    test -s "$dir/error"
    cmp "$conflict" "$dir/conflict-original"
done
if [[ $# -ge 2 ]]; then
    "$2" inspect "$modified" > "$dir/old.json"
    "$2" inspect "$current" > "$dir/upgraded.json"
    cmp "$dir/old.json" "$dir/upgraded.json"
    echo "Previous $name reader accepted the upgraded file."
fi
run undo "$current"
run extract "$current" --out "$dir/First.$ext"
cmp "$dir/First.$ext" "$source_file"
run redo "$current"
run extract "$current" --out "$dir/Last.$ext"
cmp "$dir/Last.$ext" "$modified"
printf 'initial' > "$dir/Asset.bin"
run link "$current" --file "$dir/Asset.bin" --kind mesh --role source
grep -q '"status" : "current"' "$dir/result.json"
printf 'next' > "$dir/Asset.bin"
run verify "$current"
grep -q '"status" : "changed"' "$dir/result.json"
run relink "$current" --file "$dir/Asset.bin" --role source
grep -q '"status" : "current"' "$dir/result.json"
run undo "$current"
grep -q '"status" : "changed"' "$dir/result.json"
run unlink "$current" --role source
reject redo "$current"
test "$(cat "$dir/Asset.bin")" = next
run unpack "$current" --out "$dir/Archive"
run verify "$dir/Archive"
grep -q '"verified" : true' "$dir/result.json"
run pack "$dir/Archive" --out "$dir/Restored.$ext"
cmp "$current" "$dir/Restored.$ext"
run extract "$dir/Restored.$ext" --original --out "$dir/Original.$ext"
cmp "$source_file" "$dir/Original.$ext"
check_sample() {
    local example="$1" file="$dir/History.${1##*.}"
    cp "$example" "$file"
    run verify "$file"
    grep -q '"count" : 4' "$dir/result.json"
    grep -q '"cursor" : 3' "$dir/result.json"
    run redo "$file"
    grep -q '"cursor" : 4' "$dir/result.json"
    run undo "$file"
    cmp "$file" "$example"
}
check_sample "Examples/History.$ext"
if [[ "$name" == face-animation ]]; then check_sample Examples/Performance.facestyle; fi
echo "$name passed CLI history, stale link, branch, archive and exact recovery tests."
