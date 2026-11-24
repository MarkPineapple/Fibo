#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
cd "$root"
mkdir -p ios/build/preview-iphoneos

sdk=$(xcrun --sdk iphoneos --show-sdk-path)
[[ -d "$sdk" ]]

xcrun -sdk iphoneos metal \
  -fmetal-math-mode=safe \
  -fmetal-math-fp32-functions=precise \
  -mios-version-min=17.0 -Werror \
  -c ios/FilmCamera/PreviewShaders/preview.metal \
  -o ios/build/preview-iphoneos/preview.air

xcrun -sdk iphoneos metallib \
  ios/build/preview-iphoneos/preview.air \
  -o ios/build/preview-iphoneos/preview.metallib

major=$(xcrun -sdk iphoneos metal-readobj \
  --file-headers ios/build/preview-iphoneos/preview.metallib \
  | awk '/PlatformMajor:/ {print $2; exit}')
[[ "$major" == "17" ]]
