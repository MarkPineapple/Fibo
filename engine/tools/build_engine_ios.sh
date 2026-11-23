#!/bin/bash
# Build the existing engine for an iPhone arm64 target. No algorithm sources
# are copied or rewritten, and no Metal source is handed to the app target.
set -euo pipefail

tools=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
eng=$(CDPATH= cd -- "$tools/.." && pwd)
root=$(CDPATH= cd -- "$eng/.." && pwd)
out="$root/ios/build/engine-iphoneos"
obj="$out/obj"
air="$out/air"
res="$out/EngineResources"
rm -rf "$out"
mkdir -p "$obj" "$air" "$res"

sdk=$(xcrun --sdk iphoneos --show-sdk-path)
cxx=$(xcrun --sdk iphoneos --find clang++)
includes=(-I"$eng/include" -I"$eng/src" -I"$eng/src/core" -I"$eng/third_party/metal-cpp")
cxxflags=(-target arm64-apple-ios17.0 -isysroot "$sdk" -std=c++20 -O2 -Wall -Wextra)
math_flags=(-fmetal-math-mode=safe -fmetal-math-fp32-functions=precise)

shopt -s nullglob
sources=("$eng"/src/core/*.cpp "$eng"/src/gpu/*.cpp "$eng"/src/pipeline/*.cpp)
shaders=("$eng"/src/shaders/*.metal)
shopt -u nullglob
if [[ ${#sources[@]} -eq 0 || ${#shaders[@]} -eq 0 ]]; then
  echo "build_engine_ios.sh: engine sources or shaders are missing" >&2
  exit 1
fi

source_names=()
for src in "${sources[@]}"; do
  name=$(basename "$src" .cpp)
  for ((index = 0; index < ${#source_names[@]}; index++)); do
    if [[ "${source_names[$index]}" == "$name" ]]; then
      echo "build_engine_ios.sh: duplicate source basename '$name.cpp' would overwrite objects" >&2
      exit 1
    fi
  done
  source_names+=("$name")
done

objects=()
for src in "${sources[@]}"; do
  o="$obj/$(basename "$src" .cpp).o"
  "$cxx" "${cxxflags[@]}" "${includes[@]}" -c "$src" -o "$o"
  objects+=("$o")
done
xcrun --sdk iphoneos libtool -static -o "$out/libspektralab_engine.a" "${objects[@]}"

airs=()
for shader in "${shaders[@]}"; do
  a="$air/$(basename "$shader" .metal).air"
  xcrun -sdk iphoneos metal "${math_flags[@]}" -mios-version-min=17.0 \
    -Werror -c "$shader" -o "$a"
  airs+=("$a")
done

rsync -a --exclude '*.metallib' --exclude '*.metalar' "$eng/resources/" "$res/"
if [[ -d "$eng/resources_product/profiles" ]]; then
  cp "$eng/resources_product/profiles/"*.json "$res/profiles/"
  cp "$eng/resources_product/NOTICE.md" "$res/PRODUCT_PROFILES_NOTICE.md"
  cp "$eng/resources_product/neutral_print_filters_colour.json" "$res/"
fi
mkdir -p "$res/Licenses"
cp "$root/license/LICENSE" "$res/Licenses/GPL-3.0.txt"
cp "$root/license/NOTICE.md" "$res/Licenses/NOTICE.md"
cp "$root/license/SPEKTRAFILM_LICENSE.txt" "$res/Licenses/SPEKTRAFILM_LICENSE.txt"
cp "$eng/third_party/metal-cpp/LICENSE.txt" "$res/Licenses/METAL_CPP_LICENSE.txt"

xcrun -sdk iphoneos metallib "${airs[@]}" -o "$res/spektralab.metallib"
major=$(xcrun -sdk iphoneos metal-readobj --file-headers "$res/spektralab.metallib" \
  | awk '/PlatformMajor:/ {print $2; exit}')
if [[ "$major" != "17" ]]; then
  echo "build_engine_ios.sh: metallib targets iOS $major, not 17.0" >&2
  exit 1
fi
git -C "$root" log -1 --format='%H %cs' -- engine > "$res/ENGINE-COMMIT.txt"
echo "static lib -> $out/libspektralab_engine.a"
echo "resources  -> $res"
