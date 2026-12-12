#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scheme='NeuralLightStudio'
name='Neural Light Studio'
mode=${1:-run}
case "$mode" in
  run|--verify|--debug|--logs|--telemetry|--build) ;;
  *) echo "usage: $0 [--build|--verify|--debug|--logs|--telemetry]" >&2; exit 2 ;;
esac
xcodebuild -project "$scheme.xcodeproj" -scheme "$scheme" -configuration Debug -destination 'platform=macOS,arch=arm64' -derivedDataPath "$PWD/build" -quiet build
app="$PWD/build/Build/Products/Debug/$name.app"
case "$mode" in
  --build) echo "$app" ;;
  --debug) exec lldb "$app/Contents/MacOS/$name" ;;
  --verify) exec ./script/test.sh ;;
  --logs|--telemetry)
    open "$app"
    exec /usr/bin/log stream --level info --predicate "process == '$name'" ;;
  *) open "$app" ;;
esac
