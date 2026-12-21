#!/bin/bash
# Sourced by ci_ios_recipes.sh; callers provide the shared resource paths.

ci_bake_recipe() {
  local id="$1"
  python3 ios/FilmCamera/tools/bake_preview_lut.py \
    --library "$MAC_LIBRARY" \
    --resources "$MAC_RESOURCES" \
    --recipe "$RECIPE_DIR/$id.json" \
    --output "$GENERATED_PREVIEW" --write || return $?
  python3 ios/FilmCamera/tools/bake_preview_lut.py \
    --recipe "$RECIPE_DIR/$id.json" \
    --output "$GENERATED_PREVIEW" --check || return $?

  python3 ios/FilmCamera/tools/bake_preview_lut.py \
    --library "$MAC_LIBRARY" \
    --resources "$MAC_RESOURCES" \
    --recipe "$RECIPE_DIR/$id.json" \
    --output "$REBAKE_PREVIEW" --write || return $?
  python3 ios/FilmCamera/tools/bake_preview_lut.py \
    --recipe "$RECIPE_DIR/$id.json" \
    --output "$REBAKE_PREVIEW" --check || return $?
  cmp "$GENERATED_PREVIEW/$id.rgba32f" "$REBAKE_PREVIEW/$id.rgba32f" || return $?
  cmp "$GENERATED_PREVIEW/$id.json" "$REBAKE_PREVIEW/$id.json" || return $?
}

ci_bake_all_recipes() {
  local id
  for id in original.daylight_250d original.portrait_400 original.tungsten_500t; do
    ci_bake_recipe "$id" || return $?
  done
}

ci_end_to_end_recipe() {
  local id="$1"
  local report_status
  if python3 ios/FilmCamera/tools/preview_color_report.py \
      --library "$MAC_LIBRARY" --resources "$MAC_RESOURCES" \
      --recipe "$RECIPE_DIR/$id.json" --preview "$GENERATED_PREVIEW" \
      --output "$VALIDATION/Colour/$id/End-to-end" --end-to-end; then
    report_status=0
  else
    report_status=$?
  fi
  case "$report_status" in
    0|3) return 0 ;;
    *) return "$report_status" ;;
  esac
}

ci_end_to_end_all_recipes() {
  local id
  for id in original.daylight_250d original.portrait_400 original.tungsten_500t; do
    ci_end_to_end_recipe "$id" || return $?
  done
}
