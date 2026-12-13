#!/bin/bash
# Check the vendored sender, host and example with a private offline channel.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
shasum -a 256 -c script/studio-link-1.0.sha256
mkdir -p build
scratch="$(mktemp -d "$PWD/build/link.XXXXXXXX")"
cleanup() {
    if [[ "$scratch" == "$PWD"/build/link.???????? && -d "$scratch" ]]; then rm -rf -- "$scratch"; fi
}
trap cleanup EXIT
export STUDIO_LINK_ROOT="$scratch"
name="$(awk -F'"' '/let cli =/{print $2; exit}' Sources/Kit/Studio.swift)"
ext="$(awk -F'"' '/let projectExtension =/{print $2; exit}' Sources/Kit/Studio.swift)"
sample="Examples/Sample.$ext"
if [[ $# -ge 1 ]]; then cli="$1"; else
    swift build -j 3 --product "$name"
    cli="$(swift build --show-bin-path)/$name"
fi
case "$name" in
    haptic-composer) file="$sample" ;;
    neural-motion) file="$scratch/sample.nmotion" ;;
    neural-skin) file="$scratch/sample.nskinmodel" ;;
    neural-light) file="$scratch/sample.nlight" ;;
    terrain-studio) file="$scratch/sample.terrain" ;;
    svo-bake) file="$scratch/sample.svo" ;;
    face-animation) file="$scratch/sample.facetrack" ;;
    *) echo "Unknown product" >&2; exit 1 ;;
esac
if [[ "$file" != "$sample" ]]; then "$cli" export "$sample" --out "$file"; fi
"$cli" link send "$file" --channel local --id preview > "$scratch/ticket.json"
[[ "$(plutil -extract seq raw "$scratch/ticket.json")" = 1 ]]
[[ "$(plutil -extract tool raw "$scratch/ticket.json")" = "$name" ]]
[[ "$("$cli" link status --channel local --seq 1)" = pending ]]
cc -std=c99 -pedantic -Wall -Wextra -Werror -IRuntime Examples/receiver.c -o "$scratch/receiver"
"$scratch/receiver" "$scratch/local" > "$scratch/seen.txt"
grep -F "1 $name " "$scratch/seen.txt"
"$cli" link status --channel local --seq 1 > "$scratch/ack.json"
[[ "$(plutil -extract status raw "$scratch/ack.json")" = rejected ]]
reason="inspection only"
if [[ "$name" = terrain-studio ]]; then
    reason="simulation requires an authoritative host"
    grep '  manifest.json ' "$scratch/seen.txt"
fi
[[ "$(plutil -extract message raw "$scratch/ack.json")" = "$reason" ]]
[[ -z "$("$scratch/receiver" "$scratch/local")" ]]
echo "$name passed the offline sender and C99 inspection test."
