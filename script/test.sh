#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
swift test -j 3
swift build -j 3
cli="$(swift build --show-bin-path)/neural-light"
example="$PWD/Examples/Sample.nlightproject"
work="$(mktemp -d "$PWD/build/check.XXXXXXXX")"
"$cli" demo --out "$work/Sample.nlightproject"
cmp "$example" "$work/Sample.nlightproject"
mkdir -p "$work/Volume/Command Line" "$work/Volume/Runtime" "$work/Other"
cp "$cli" "$work/Volume/Command Line/neural-light"
cp Runtime/nlight_decoder.h Runtime/nlight_decode.metal "$work/Volume/Runtime/"
(cd "$work/Other" && "$work/Volume/Command Line/neural-light" export-decoder --out "$work/Decoders")
cmp Runtime/nlight_decoder.h "$work/Decoders/nlight_decoder.h"
cmp Runtime/nlight_decode.metal "$work/Decoders/nlight_decode.metal"
"$cli" inspect "$example"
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
open -n -g -a "$app" --env "STUDIO_SMOKE_RESULT=$work/render.txt" "$work/Sample.nlightproject"
for ((i=0;i<180;i++)); do
    if test -s "$work/render.txt" && test -s "$work/render.txt.pid"; then
        pid="$(cat "$work/render.txt.pid")"
        if ! kill -0 "$pid" 2>/dev/null; then
            cat "$work/render.txt"
            grep -q 'Sample: Metal frame completed' "$work/render.txt"
            echo 'Verified test application exit.'
            exit 0
        fi
    fi
    sleep 0.5
done
echo 'Sample rendering or application shutdown timed out.' >&2
exit 1
