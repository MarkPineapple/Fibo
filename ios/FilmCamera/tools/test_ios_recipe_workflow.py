#!/usr/bin/env python3
"""Static contract for the manual macOS recipe build; never claims a cloud run."""
from __future__ import annotations

import re
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
APP = HERE.parent
ROOT = APP.parents[1]
WORKFLOW = ROOT / ".github/workflows/ios-film-recipes.yml"
SCRIPT = HERE / "ci_ios_recipes.sh"
REQUIREMENTS = HERE / "requirements-recipes.txt"
RECIPE_IDS = (
    "original.daylight_250d",
    "original.portrait_400",
    "original.tungsten_500t",
)


def read_missing_as_empty(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8")
    except FileNotFoundError:
        return ""


def yaml_section(text: str, key: str) -> str:
    match = re.search(rf"(?m)^{re.escape(key)}:\s*$", text)
    if match is None:
        return ""
    tail = text[match.end():]
    next_key = re.search(r"(?m)^[A-Za-z_][A-Za-z0-9_-]*:\s*", tail)
    return tail[:next_key.start()] if next_key else tail


class IOSRecipeWorkflowContractTests(unittest.TestCase):
    def setUp(self):
        self.workflow = read_missing_as_empty(WORKFLOW)
        self.script = read_missing_as_empty(SCRIPT)
        self.requirements = read_missing_as_empty(REQUIREMENTS)

    def assert_ordered(self, text: str, tokens):
        positions = []
        for token in tokens:
            self.assertIn(token, text)
            positions.append(text.index(token))
        self.assertEqual(sorted(positions), positions)

    def test_workflow_is_manual_only_with_verified_runner_and_permissions(self):
        triggers = yaml_section(self.workflow, "on")
        self.assertRegex(triggers, r"(?m)^  workflow_dispatch:\s*(?:\{\})?\s*$")
        for trigger in ("push", "pull_request", "schedule", "workflow_call"):
            self.assertNotRegex(triggers, rf"(?m)^  {trigger}:")
        permissions = yaml_section(self.workflow, "permissions")
        self.assertEqual(["  contents: read"], [
            line for line in permissions.splitlines() if line.strip()
        ])
        self.assertRegex(self.workflow, r"(?m)^\s+runs-on: macos-26\s*$")
        self.assertNotIn("xcode-27", self.workflow)
        self.assertIn("sudo xcode-select -s /Applications/Xcode_26.6.app", self.workflow)
        self.assertIn("xcodebuild -version", self.workflow)
        self.assertIn("xcrun -sdk macosx metal --version", self.workflow)
        self.assertIn("xcrun -sdk macosx --find metallib", self.workflow)
        self.assertIn("xcrun -sdk iphoneos --find metal", self.workflow)
        self.assertIn("xcrun -sdk iphoneos --find metallib", self.workflow)
        self.assertIn("command -v xcodegen", self.workflow)
        self.assertIn("brew install xcodegen", self.workflow)

    def test_python_and_numpy_versions_match_the_verified_toolchain(self):
        self.assertIn("actions/checkout@v4", self.workflow)
        self.assertIn("actions/setup-python@v5", self.workflow)
        self.assertRegex(self.workflow, r"(?m)^\s+python-version: ['\"]3\.12['\"]\s*$")
        self.assertEqual(["numpy==1.26.0"], self.requirements.splitlines())
        self.assertIn(
            "python3 -m pip install --requirement ios/FilmCamera/tools/requirements-recipes.txt",
            self.workflow,
        )

    def test_pipeline_builds_real_engines_and_rebakes_every_recipe(self):
        self.assertIn("set -euo pipefail", self.script)
        self.assertRegex(self.script, r'CI_ARTIFACT_ROOT:\?')
        self.assert_ordered(self.script, [
            "bash engine/build.sh all",
            "recipe_materials.py stage",
            "bash engine/tools/build_engine_ios.sh",
            "check-lock",
            'cp "$ROOT/engine/resources/spektralab.metallib" "$MAC_RESOURCES/"',
            'validate_recipes.py check',
        ])
        for recipe_id in RECIPE_IDS:
            self.assertIn(recipe_id, self.script)
        for directory in ("GENERATED_PREVIEW", "REBAKE_PREVIEW"):
            self.assertIn(f'--output "${directory}" --write', self.script)
            self.assertIn(f'--output "${directory}" --check', self.script)
        self.assertIn(
            'cmp "$GENERATED_PREVIEW/$id.rgba32f" "$REBAKE_PREVIEW/$id.rgba32f"',
            self.script,
        )
        self.assertIn('cmp "$GENERATED_PREVIEW/$id.json" "$REBAKE_PREVIEW/$id.json"', self.script)
        self.assertIn('export PYTHONPATH="$ROOT/engine/tests${PYTHONPATH:+:$PYTHONPATH}"', self.script)
        for line in self.script.splitlines():
            if line.lstrip().startswith("cmp "):
                self.assertNotIn("ios/FilmCamera/Resources/Preview", line)
        self.assertNotIn("git show", self.script)

    def test_real_benchmarks_colour_reports_and_native_gates_are_required(self):
        for token in (
            "validate_recipes.py benchmark",
            "preview_color_report.py",
            "--lut-only",
            "--end-to-end",
            "report_status=$?",
            "0|3)",
            "engine/build/gpu_smoke engine/resources/spektralab.metallib",
            "bash engine/tests/check_math_guard.sh",
            "engine/tests/minilab_resource_checks.py",
            "engine/tests/minilab_catalog_check.py",
            "bash ios/FilmCamera/tools/build_preview_metallib.sh",
        ):
            self.assertIn(token, self.script)
        self.assertIn("--library", self.script)
        self.assertIn('libspektralab_engine.dylib', self.script)

    def test_current_assets_are_injected_before_unsigned_debug_release_builds(self):
        self.assert_ordered(self.script, [
            "bash ios/FilmCamera/tools/build_preview_metallib.sh",
            "mkdir -p ios/FilmCamera/Resources/Preview",
            'cp "$GENERATED_PREVIEW/$id.json" "ios/FilmCamera/Resources/Preview/$id.json"',
            'cp "$GENERATED_PREVIEW/$id.rgba32f" "ios/FilmCamera/Resources/Preview/$id.rgba32f"',
            "xcodegen generate",
            "-scheme FilmCamera -configuration Debug",
            "-scheme FilmCamera -configuration Release",
            "ditto -c -k --sequesterRsrc --keepParent",
            "shasum -a 256 FilmCamera-unsigned.app.zip",
        ])
        self.assertIn("431244", self.script)
        self.assertIn("-destination 'generic/platform=iOS'", self.script)
        self.assertEqual(2, self.script.count("CODE_SIGNING_ALLOWED=NO build"))
        self.assertIn("DerivedData-Release/Build/Products/Release-iphoneos/FilmCamera.app", self.script)
        self.assertIn("FilmCamera-unsigned.app.zip.sha256", self.script)

    def test_workflow_preserves_logs_and_uploads_only_real_artifacts(self):
        self.assertIn("set -o pipefail", self.workflow)
        self.assertIn('tee "$CI_ARTIFACT_ROOT/Logs/ci_ios_recipes.log"', self.workflow)
        self.assertGreaterEqual(self.workflow.count("if: always()"), 2)
        self.assertIn("if: success()", self.workflow)
        for token in (
            "${{ env.CI_ARTIFACT_ROOT }}/Generated/Resources/Preview/",
            "${{ env.CI_ARTIFACT_ROOT }}/Rebake/Resources/Preview/",
            "${{ env.CI_ARTIFACT_ROOT }}/Validation/",
            "ios/build/preview-iphoneos/preview.metallib",
            "${{ env.CI_ARTIFACT_ROOT }}/App/EngineResources/",
            "engine/build/spektralab.metallib",
            "${{ env.CI_ARTIFACT_ROOT }}/FilmCamera-unsigned.app.zip",
            "${{ env.CI_ARTIFACT_ROOT }}/FilmCamera-unsigned.app.zip.sha256",
            "${{ env.CI_ARTIFACT_ROOT }}/Logs/",
            "VALIDATION-BOUNDARY.md",
            "if-no-files-found: error",
        ):
            self.assertIn(token, self.workflow)

    def test_no_push_signing_ipa_device_tests_fallbacks_or_bash4_only_syntax(self):
        self.assertTrue(self.workflow, f"missing {WORKFLOW}")
        self.assertTrue(self.script, f"missing {SCRIPT}")
        combined = self.workflow + "\n" + self.script
        for forbidden in (
            "git push", "codesign", "CODE_SIGNING_ALLOWED=YES", "-exportArchive",
            "exportOptionsPlist", "notarytool", "platform=iOS Simulator",
            "declare -A", "mapfile", "readarray", "coproc", ";;&",
        ):
            self.assertNotIn(forbidden, combined)
        self.assertNotRegex(combined, r"xcodebuild[^\n]*\s+test(?:\s|$)")
        self.assertNotIn("identity", self.script.lower())
        self.assertNotIn("synthetic", self.script.lower())


if __name__ == "__main__":
    unittest.main()
