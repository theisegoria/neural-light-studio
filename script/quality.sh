#!/bin/sh
# Each exported comparison includes the sampled models, raw JSON and a readable report.
set -eu
cd "$(dirname "$0")/.."
cli=${LIGHT_CLI:-.build/release/neural-light}
out=${1:?Pass a fresh output folder}
test -x "$cli" || { echo "Build the release CLI first." >&2; exit 1; }
mkdir "$out"
for name in Sample Shutters; do
    "$cli" compare "Examples/$name.nlightproject" --cpu --gpu --out "$out/$name"
    test -s "$out/$name/Quality.md"
done
