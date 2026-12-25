#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
swift test -j 3
swift build -j 3
cli="$(swift build --show-bin-path)/neural-light"
version="$(awk -F '"' '/public static let version = /{print $2}' Sources/Kit/Studio.swift)"
test "$("$cli" --version)" = "neural-light $version"
example="$PWD/Examples/Sample.nlightproject"
work="$(mktemp -d "$PWD/build/check.XXXXXXXX")"
"$cli" demo --out "$work/Sample.nlightproject"
cmp "$example" "$work/Sample.nlightproject"
./script/test_output_paths.sh "$cli"
mkdir -p "$work/Volume/Command Line" "$work/Volume/Runtime" "$work/Other"
cp "$cli" "$work/Volume/Command Line/neural-light"
cp Runtime/nlight_decoder.h Runtime/nlight_decode.metal "$work/Volume/Runtime/"
(cd "$work/Other" && "$work/Volume/Command Line/neural-light" export-decoder --out "$work/Decoders")
cmp Runtime/nlight_decoder.h "$work/Decoders/nlight_decoder.h"
cmp Runtime/nlight_decode.metal "$work/Decoders/nlight_decode.metal"
"$cli" inspect "$example"
# Explicit lights, a layer split and the names sidecar. The field itself stays NLGT v1.
"$cli" lights "$example" --from Examples/Lights.gltf --out "$work/Rig.nlightproject" --layers 2 | grep -q '"kind" : "spot"'
"$cli" layer-split "$work/Rig.nlightproject" lamp0 --lights 1 --out "$work/Split.nlightproject" > /dev/null
"$cli" names "$work/Split.nlightproject" --out "$work/Split.nlightnames"
"$cli" inspect "$work/Split.nlightnames" | grep -q 'Layer names v1 · 3 layers'
"$cli" export "$work/Split.nlightproject" --out "$work/Lit.nlight"
cmp "$work/Split.nlightnames" "$work/Lit.nlightnames"
"$cli" inspect "$work/Lit.nlight" | grep -q 'NLGT v1 · 3 layers'
# Merging the split layer back restores the project that was split.
"$cli" layer-merge "$work/Split.nlightproject" lamp0 --from lamp2 --out "$work/Merged.nlightproject" > /dev/null
cmp "$work/Rig.nlightproject" "$work/Merged.nlightproject"
./script/test_history.sh "$cli"
"$cli" preview "$example"
"$cli" export "$example" --out "$work/Baked.nlight"
test -s "$work/Baked.nlight" || test -d "$work/Baked.nlight"
./script/build_and_run.sh --build
app="$PWD/build/Build/Products/Debug/Neural Light Studio.app"
# Compare the independent SwiftPM and Xcode products before launching the app.
"$cli" inspect "$example" > "$work/swiftpm.json"
"$app/Contents/MacOS/neural-light" inspect "$example" > "$work/xcode.json"
cmp "$work/swiftpm.json" "$work/xcode.json"
"$app/Contents/MacOS/neural-light" compare "$example" --cpu --json --out "$work/Compare" > "$work/measurement.json"
test "$(plutil -extract leakSetCount raw "$work/measurement.json")" -gt 0
for model in Order1 Order2 Visibility; do
    file="$work/Compare/$model.nprobe"
    test "$(wc -c < "$file")" -eq "$(wc -c < "$work/Compare/Field.nlight")"
    "$cli" inspect "$file" | grep -q 'NLPG v1'
    "$cli" decode "$file" 1 0 1 0 1 0 > "$work/$model.rgb"
done
cmp Examples/Shutters.nlightproject "$app/Contents/Resources/Shutters.nlightproject"
model="$work/States/States.nlight"
"$cli" state-bake Examples/Shutters.nlightproject --out "$work/States"
"$app/Contents/MacOS/neural-light" export Examples/Shutters.nlightproject --out "$work/Export.nlight"
cmp "$model" "$work/Export.nlight"
cc -std=c99 -Wall -Wextra -Werror -I "$work/States" Examples/state_decode.c -lm -o "$work/decoder"
"$work/decoder" "$model" 1 0 0.5 0 > "$work/c.rgb"
"$cli" state-decode "$model" 1,0,0.5,0 0.7 0 1 0 1 0 > "$work/cli.rgb"
awk 'NF!=3 {exit 1} NR==1 {for(i=1;i<=3;i++) rgb[i]=$i}
    NR==2 {for(i=1;i<=3;i++) if (($i-rgb[i])^2 > 1e-10) exit 1}
    END {if (NR!=2) exit 1}' "$work/c.rgb" "$work/cli.rgb"
if "$work/decoder" "$model" 1 1 0 0 2>/dev/null; then echo "Accepted conflicting variants"; exit 1; fi
cmp Examples/Screen.nlightproject "$app/Contents/Resources/Screen.nlightproject"
cmp Examples/ScreenRig.nlightproject "$app/Contents/Resources/ScreenRig.nlightproject"
cmp Examples/Gallery.nlightproject "$app/Contents/Resources/Gallery.nlightproject"
"$cli" import Examples/Screen.gltf --out "$work/ScreenBase.nlightproject"
"$cli" states "$work/ScreenBase.nlightproject" --groups Examples/Screen.json --out "$work/Screen.nlightproject"
cmp "$work/Screen.nlightproject" Examples/Screen.nlightproject
"$app/Contents/MacOS/neural-light" state-bake "$work/Screen.nlightproject" --out "$work/Screen" --corrections
test "$(plutil -extract corrections.version raw "$work/Screen/Report.json")" = 2
cmp Runtime/nlight_decoder.h "$work/Screen/nlight_decoder.h"
cmp Runtime/nlight_decode.metal "$work/Screen/nlight_decode.metal"
"$work/decoder" "$work/Screen/States.nlight" 1 1 0 1 --corrections "$work/Screen/States.nlrc" > "$work/c3.rgb"
"$cli" state-decode "$work/Screen/States.nlight" 1,1,0,1 0.7 0 1 0 1 0 --corrections "$work/Screen/States.nlrc" > "$work/cli3.rgb"
awk 'NF!=3 {exit 1} NR==1 {for(i=1;i<=3;i++) rgb[i]=$i}
    NR==2 {for(i=1;i<=3;i++) if (($i-rgb[i])^2 > 1e-10) exit 1}
    END {if (NR!=2) exit 1}' "$work/c3.rgb" "$work/cli3.rgb"
open -n -g -a "$app" --env "STUDIO_SMOKE_RESULT=$work/render.txt" "$work/Sample.nlightproject"
for ((i=0;i<180;i++)); do
    if test -s "$work/render.txt" && test -s "$work/render.txt.pid"; then
        pid="$(cat "$work/render.txt.pid")"
        if ! kill -0 "$pid" 2>/dev/null; then
            cat "$work/render.txt"
            grep -q 'Sample: Metal frame completed' "$work/render.txt"
            grep -q 'Shutters: Metal frame completed' "$work/render.txt"
            echo 'Verified test application exit.'
            exit 0
        fi
    fi
    sleep 0.5
done
echo 'Sample rendering or application shutdown timed out.' >&2
exit 1
