#!/bin/bash
# Use disposable projects and catch unsafe field paths before any baking.
set -euo pipefail
cd "$(dirname "$0")/.."
cli="${1:?Pass the built neural-light executable}"
work="$(mktemp -d "${TMPDIR:-/tmp}/light-outputs.XXXXXXXX")"
cleanup_outputs() {
    if [[ "$work" == */light-outputs.???????? && -d "$work" && ! -L "$work" ]]; then
        rm -rf -- "$work"
    fi
}
trap cleanup_outputs EXIT
reject() {
    if "$cli" "$@" >"$work/result" 2>&1; then
        echo "Unexpected success for $*" >&2
        exit 1
    fi
}

mkdir "$work/real"
project="$work/real/Source.nlightproject"
"$cli" demo --out "$project" >/dev/null
cmp Examples/Sample.nlightproject "$project"
printf '\n' >> "$project"
cp "$project" "$work/original"
ln -s "$project" "$work/symlink"
ln -s "$work/real" "$work/alias"
ln "$project" "$work/hardlink"
for target in "$project" "$work/symlink" "$work/hardlink" "$work/alias/Source.nlightproject"; do
    reject demo --out "$target"
    reject export "$project" --out "$target"
    cmp "$work/original" "$project"
    [[ "$project" -ef "$target" ]]
done
[[ -L "$work/symlink" && -L "$work/alias" ]]

other="$work/Other.NLIGHTPROJECT"
cp Examples/Shutters.nlightproject "$other"
reject import Examples/Screen.gltf --out "$other"
reject sample "$project" --cpu --out "$other"
reject export "$project" --out "$other"
ln -s "$other" "$work/Other.nlight"
reject export "$project" --out "$work/Other.nlight"
[[ -L "$work/Other.nlight" ]]
cmp Examples/Shutters.nlightproject "$other"

named="$work/Named.nlightproject"
"$cli" layer-name "$project" lamp0 Window --out "$named" >/dev/null
cp "$named" "$work/named-original"
printf 'prior field' >"$work/Room.nlight"
"$cli" names "$named" --out "$work/Room.nlightnames" >/dev/null
cp "$work/Room.nlightnames" "$work/previous-names"
reject export "$project" --out "$work/Room.nlight"
grep -q 'Room.nlightnames already exists' "$work/result"
[[ "$(cat "$work/Room.nlight")" == 'prior field' ]]
cmp "$work/Room.nlightnames" "$work/previous-names"
reject export "$named" --out "$work/Field.NLIGHTNAMES"
[[ ! -e "$work/Field.NLIGHTNAMES" ]]
for kind in symlink hardlink text folder; do
    field="$work/$kind.nlight"
    names="$work/$kind.nlightnames"
    printf 'prior field' >"$field"
    case "$kind" in
        symlink) ln -s "$named" "$names" ;;
        hardlink) ln "$named" "$names" ;;
        text) printf 'other file' >"$names" ;;
        folder) mkdir "$names" ;;
    esac
    reject export "$named" --out "$field"
    cmp "$work/named-original" "$named"
    [[ "$(cat "$field")" == 'prior field' ]]
    case "$kind" in
        symlink) [[ -L "$names" && "$names" -ef "$named" ]] ;;
        hardlink) [[ "$names" -ef "$named" ]] ;;
        text) [[ "$(cat "$names")" == 'other file' ]] ;;
        folder) [[ -d "$names" ]] ;;
    esac
done

linked="$work/Linked.nlightproject"
"$cli" history init "$named" --out "$linked" >/dev/null
printf 'mesh' >"$work/rig.bin"
"$cli" history link "$linked" --kind mesh --role rig --file "$work/rig.bin" >/dev/null
cp "$linked" "$work/linked-original"
edited="$work/Edited.nlightproject"
apply=(curves "$linked" Examples/Failure.nlightcurves --time 3 --out)
reject "${apply[@]}" "$work/real/Moved.nlightproject"
[[ ! -e "$work/real/Moved.nlightproject" ]]
"$cli" "${apply[@]}" "$edited" >/dev/null
reject "${apply[@]}" "$edited"
"$cli" history verify "$edited" | grep -q '"status" : "current"'
"$cli" history undo "$edited" >/dev/null
"$cli" history extract "$edited" --out "$work/Restored.nlightproject" >/dev/null
cmp "$work/named-original" "$work/Restored.nlightproject"
cmp "$work/linked-original" "$linked"
echo "Verified protected project and field paths, implicit layer names and linked undo."
