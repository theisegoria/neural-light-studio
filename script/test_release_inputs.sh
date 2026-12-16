#!/bin/bash
# Exercise staging against isolated copies, without signing or launching an app.
set -euo pipefail
fail() { printf 'release test: %s\n' "$*" >&2; exit 1; }
root="$(cd "$(dirname "$0")/.." && pwd -P)"
source "$root/script/release-payload.sh"
sample="$(grep '^Examples/Sample[.]' "$root/script/release-files.txt")"
work="$(mktemp -d "${TMPDIR:-/tmp}/release-inputs.XXXXXXXX")"
cleanup() {
    if [[ "$work" == */release-inputs.???????? && -d "$work" ]]; then rm -rf -- "$work"; fi
}
trap cleanup EXIT
read_release_files
# Keep the byte-for-byte copy tests below independent of the final link pass.
stage_release_files "$work/links"
revision="$(release_revision)"
if [[ -z "$revision" ]]; then
    pin_release_links "$work/links" ""
    cmp "$root/README.md" "$work/links/README.md"
else
    if (root="$work/links"; pin_release_links "$root" "$revision") >/dev/null 2>&1; then
        fail "Accepted source as release folder."
    fi
    read -r project _ < "$root/script/release-links.txt"
    base="https://github.com/theisegoria/$project"
    guide="$work/links/docs/Release.md"
    printf '\n[source](../script/release-files.txt#L1) [local](Benchmarks.md) [other](../script/release.sh)\n' >> "$guide"
    pin_release_links "$work/links" "$revision"
    grep -Fqx "[source]($base/blob/$revision/script/release-files.txt#L1) [local](Benchmarks.md) [other](../script/release.sh)" "$guide"
    grep -Fq "]($base/tree/$revision/" "$work/links/README.md"
    cmp "$root/$sample" "$work/links/$sample"
fi
stage_release_files "$work/checkout"
mkdir "$work/checkout/script"
cp "$root/script/release-files.txt" "$work/checkout/script/"
root="$work/checkout"
printf 'private\n' > "$root/Examples/local.jsonl"
printf 'private\n' > "$root/docs/local.md"
read_release_files
stage_release_files "$work/disk"
[[ ! -e "$work/disk/Examples/local.jsonl" && ! -e "$work/disk/docs/local.md" ]] || fail "Unexpected development files shipped."
for entry in "${release_files[@]}"; do
    cmp "$root/$entry" "$work/disk/$entry"
    if [[ "$entry" == *.sh ]]; then test -x "$work/disk/$entry"; fi
done
mkdir -p "$work/app/Contents/Resources"
cp -R "$work/disk/Runtime" "$work/app/Contents/Resources/"
verify_bundled_runtime "$work/app" "$work/disk"
printf 'different\n' > "$work/app/Contents/Resources/Runtime/other.h"
if (verify_bundled_runtime "$work/app" "$work/disk") >/dev/null 2>&1; then fail "Accepted modified bundled Runtime."; fi
printf 'private\n' > "$root/Runtime/.hidden"
if (read_release_files) >/dev/null 2>&1; then fail "Accepted hidden runtime input."; fi
mv "$root/Runtime/.hidden" "$work/discarded"
mv "$root/$sample" "$work/original"
if (read_release_files) >/dev/null 2>&1; then fail "Accepted missing sample."; fi
ln -s "$work/original" "$root/$sample"
if (read_release_files) >/dev/null 2>&1; then fail "Accepted linked sample."; fi
printf 'Validated %d public files and rejected unexpected release inputs.\n' "${#release_files[@]}"
