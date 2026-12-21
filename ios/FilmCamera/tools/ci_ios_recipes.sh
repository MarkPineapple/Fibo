#!/bin/bash
# Build the shipping engines, bake current preview assets, and package the app.
set -euo pipefail

ROOT=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../.." && pwd)
cd "$ROOT"
: "${CI_ARTIFACT_ROOT:?CI_ARTIFACT_ROOT must be set to an artifact directory}"

RECIPE_DIR="$ROOT/ios/FilmCamera/Resources/Recipes"
CATALOG="$RECIPE_DIR/catalog.json"
STAGED_RESOURCES="$CI_ARTIFACT_ROOT/GitBytes/EngineResources"
MAC_RESOURCES="$CI_ARTIFACT_ROOT/Mac/EngineResources"
IOS_RESOURCES="$ROOT/ios/build/engine-iphoneos/EngineResources"
MAC_LIBRARY="$ROOT/engine/build/libspektralab_engine.dylib"
GENERATED_PREVIEW="$CI_ARTIFACT_ROOT/Generated/Resources/Preview"
REBAKE_PREVIEW="$CI_ARTIFACT_ROOT/Rebake/Resources/Preview"
VALIDATION="$CI_ARTIFACT_ROOT/Validation"

rm -rf "$CI_ARTIFACT_ROOT/Generated" "$CI_ARTIFACT_ROOT/Rebake"
rm -rf "$STAGED_RESOURCES" "$MAC_RESOURCES" "$CI_ARTIFACT_ROOT/App/EngineResources"
mkdir -p "$GENERATED_PREVIEW" "$REBAKE_PREVIEW" "$VALIDATION"
mkdir -p "$MAC_RESOURCES" "$CI_ARTIFACT_ROOT/App" "$CI_ARTIFACT_ROOT/Logs"
export PYTHONPATH="$ROOT/engine/tests${PYTHONPATH:+:$PYTHONPATH}"

# The host and phone builds retain the engine's existing safe-math rules.
bash engine/build.sh all
python3 ios/FilmCamera/tools/recipe_materials.py stage \
  --repo "$ROOT" --revision HEAD --output "$STAGED_RESOURCES"
bash engine/tools/build_engine_ios.sh

cp -R "$STAGED_RESOURCES/." "$MAC_RESOURCES/"
cp -R "$IOS_RESOURCES" "$CI_ARTIFACT_ROOT/App/EngineResources"
python3 ios/FilmCamera/tools/recipe_materials.py check-lock \
  --catalog "$CATALOG" \
  --lock "$RECIPE_DIR/materials.lock.json" \
  --resources "$STAGED_RESOURCES" \
  --resources "$MAC_RESOURCES" \
  --resources "$IOS_RESOURCES"

# A host render must load the host metallib, not the phone's Metal library.
cp "$ROOT/engine/resources/spektralab.metallib" "$MAC_RESOURCES/"
[[ -f "$MAC_LIBRARY" ]]

for id in original.daylight_250d original.portrait_400 original.tungsten_500t; do
  python3 ios/FilmCamera/tools/bake_preview_lut.py \
    --library "$MAC_LIBRARY" \
    --resources "$MAC_RESOURCES" \
    --recipe "$RECIPE_DIR/$id.json" \
    --output "$GENERATED_PREVIEW" --write
  python3 ios/FilmCamera/tools/bake_preview_lut.py \
    --recipe "$RECIPE_DIR/$id.json" \
    --output "$GENERATED_PREVIEW" --check

  python3 ios/FilmCamera/tools/bake_preview_lut.py \
    --library "$MAC_LIBRARY" \
    --resources "$MAC_RESOURCES" \
    --recipe "$RECIPE_DIR/$id.json" \
    --output "$REBAKE_PREVIEW" --write
  python3 ios/FilmCamera/tools/bake_preview_lut.py \
    --recipe "$RECIPE_DIR/$id.json" \
    --output "$REBAKE_PREVIEW" --check
  cmp "$GENERATED_PREVIEW/$id.rgba32f" "$REBAKE_PREVIEW/$id.rgba32f"
  cmp "$GENERATED_PREVIEW/$id.json" "$REBAKE_PREVIEW/$id.json"
done

python3 ios/FilmCamera/tools/validate_recipes.py check \
  --catalog "$CATALOG" --resources "$MAC_RESOURCES" --preview "$GENERATED_PREVIEW"
python3 ios/FilmCamera/tools/validate_recipes.py benchmark \
  --catalog "$CATALOG" --resources "$MAC_RESOURCES" --preview "$GENERATED_PREVIEW" \
  --library "$MAC_LIBRARY" --output "$VALIDATION/Benchmark"

for id in original.daylight_250d original.portrait_400 original.tungsten_500t; do
  python3 ios/FilmCamera/tools/preview_color_report.py \
    --library "$MAC_LIBRARY" --resources "$MAC_RESOURCES" \
    --recipe "$RECIPE_DIR/$id.json" --preview "$GENERATED_PREVIEW" \
    --output "$VALIDATION/Colour/$id/LUT-only" --lut-only
  if python3 ios/FilmCamera/tools/preview_color_report.py \
      --library "$MAC_LIBRARY" --resources "$MAC_RESOURCES" \
      --recipe "$RECIPE_DIR/$id.json" --preview "$GENERATED_PREVIEW" \
      --output "$VALIDATION/Colour/$id/End-to-end" --end-to-end; then
    report_status=0
  else
    report_status=$?
  fi
  case "$report_status" in
    0|3) ;;
    *) exit "$report_status" ;;
  esac
done

engine/build/gpu_smoke engine/resources/spektralab.metallib
bash engine/tests/check_math_guard.sh
mkdir -p "$VALIDATION/Minilab"
python3 engine/tests/minilab_resource_checks.py \
  --engine "$ROOT/engine" \
  --film kodak_portra_400 --paper kodak_portra_endura \
  --output "$VALIDATION/Minilab/resource-checks.json"
python3 engine/tests/minilab_catalog_check.py "$MAC_RESOURCES"
python3 engine/tests/minilab_catalog_check.py "$IOS_RESOURCES"
bash ios/FilmCamera/tools/build_preview_metallib.sh

# Only this run's validated Generated files enter the application bundle.
mkdir -p ios/FilmCamera/Resources/Preview
for id in original.daylight_250d original.portrait_400 original.tungsten_500t; do
  [[ -f "$GENERATED_PREVIEW/$id.json" ]]
  [[ -f "$GENERATED_PREVIEW/$id.rgba32f" ]]
  lut_size=$(wc -c < "$GENERATED_PREVIEW/$id.rgba32f")
  [[ "$lut_size" -eq 431244 ]]
  cp "$GENERATED_PREVIEW/$id.json" "ios/FilmCamera/Resources/Preview/$id.json"
  cp "$GENERATED_PREVIEW/$id.rgba32f" "ios/FilmCamera/Resources/Preview/$id.rgba32f"
  python3 ios/FilmCamera/tools/bake_preview_lut.py \
    --recipe "$RECIPE_DIR/$id.json" \
    --output "ios/FilmCamera/Resources/Preview" --check
done

(cd ios/FilmCamera && xcodegen generate)
xcodebuild -project ios/FilmCamera/FilmCamera.xcodeproj \
  -scheme FilmCamera -configuration Debug \
  -destination 'generic/platform=iOS' \
  -derivedDataPath "$CI_ARTIFACT_ROOT/DerivedData-Debug" \
  CODE_SIGNING_ALLOWED=NO build
xcodebuild -project ios/FilmCamera/FilmCamera.xcodeproj \
  -scheme FilmCamera -configuration Release \
  -destination 'generic/platform=iOS' \
  -derivedDataPath "$CI_ARTIFACT_ROOT/DerivedData-Release" \
  CODE_SIGNING_ALLOWED=NO build

RELEASE_APP="$CI_ARTIFACT_ROOT/DerivedData-Release/Build/Products/Release-iphoneos/FilmCamera.app"
[[ -d "$RELEASE_APP" ]]
ditto -c -k --sequesterRsrc --keepParent \
  "$RELEASE_APP" "$CI_ARTIFACT_ROOT/FilmCamera-unsigned.app.zip"
(cd "$CI_ARTIFACT_ROOT" && \
  shasum -a 256 FilmCamera-unsigned.app.zip > FilmCamera-unsigned.app.zip.sha256)
