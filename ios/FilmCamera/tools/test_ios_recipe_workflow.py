#!/usr/bin/env python3
"""Static and shell-behavior contracts; never claims a cloud run."""
from __future__ import annotations

import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
APP = HERE.parent
ROOT = APP.parents[1]
WORKFLOW = ROOT / ".github/workflows/ios-film-recipes.yml"
SCRIPT = HERE / "ci_ios_recipes.sh"
STEPS = HERE / "ci_ios_recipe_steps.sh"
REQUIREMENTS = HERE / "requirements-recipes.txt"
BASH = shutil.which("bash") or "bash"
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
        self.steps = read_missing_as_empty(STEPS)
        self.pipeline = self.script + "\n" + self.steps
        self.requirements = read_missing_as_empty(REQUIREMENTS)

    def assert_ordered(self, text: str, tokens):
        cursor = 0
        for token in tokens:
            position = text.find(token, cursor)
            self.assertGreaterEqual(
                position, 0, f"{token!r} is missing or out of order after byte {cursor}")
            cursor = position + len(token)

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

    def test_top_level_artifact_root_rejects_unavailable_runner_context(self):
        environment = yaml_section(self.workflow, "env")
        self.assertEqual(
            ["  CI_ARTIFACT_ROOT: ${{ github.workspace }}/../ios-film-recipes-ci"],
            [line for line in environment.splitlines() if line.strip()],
        )
        self.assertNotRegex(environment, r"\$\{\{\s*runner\.")
        self.assertNotIn("${{ runner.temp }}", self.workflow)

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
            self.assertIn(recipe_id, self.pipeline)
        for directory in ("GENERATED_PREVIEW", "REBAKE_PREVIEW"):
            self.assertIn(f'--output "${directory}" --write', self.pipeline)
            self.assertIn(f'--output "${directory}" --check', self.pipeline)
        self.assertIn(
            'cmp "$GENERATED_PREVIEW/$id.rgba32f" "$REBAKE_PREVIEW/$id.rgba32f"',
            self.pipeline,
        )
        self.assertIn('cmp "$GENERATED_PREVIEW/$id.json" "$REBAKE_PREVIEW/$id.json"', self.pipeline)
        self.assertIn('export PYTHONPATH="$ROOT/engine/tests${PYTHONPATH:+:$PYTHONPATH}"', self.script)
        for line in self.pipeline.splitlines():
            if line.lstrip().startswith("cmp "):
                self.assertNotIn("ios/FilmCamera/Resources/Preview", line)
        self.assertNotIn("git show", self.pipeline)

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
            self.assertIn(token, self.pipeline)
        self.assertIn("--library", self.pipeline)
        self.assertIn('libspektralab_engine.dylib', self.pipeline)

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
        self.assertTrue(self.steps, f"missing {STEPS}")
        combined = self.workflow + "\n" + self.pipeline
        for forbidden in (
            "git push", "codesign", "CODE_SIGNING_ALLOWED=YES", "-exportArchive",
            "exportOptionsPlist", "notarytool", "platform=iOS Simulator",
            "declare -A", "mapfile", "readarray", "coproc", ";;&",
        ):
            self.assertNotIn(forbidden, combined)
        self.assertNotRegex(combined, r"xcodebuild[^\n]*\s+test(?:\s|$)")
        self.assertNotIn("identity", self.pipeline.lower())
        self.assertNotIn("synthetic", self.pipeline.lower())
        self.assertNotIn("CI_TEST", self.pipeline)


    def run_stubbed_shell(self, function, *, fail_at=None, statuses=None):
        """Run real shell functions with only external python3/cmp replaced."""
        with tempfile.TemporaryDirectory(prefix="ios-recipe-ci-contract-") as temporary:
            root = Path(temporary)
            binary = root / "bin"
            binary.mkdir()
            call_log = root / "calls.log"
            call_log.write_text("", encoding="utf-8")
            stub = """#!/bin/bash
set -u
tool=$(basename "$0")
printf '%s' "$tool" >> "$CALL_LOG"
for argument in "$@"; do
  printf '\\t%s' "$argument" >> "$CALL_LOG"
done
printf '\\n' >> "$CALL_LOG"
call_count=$(wc -l < "$CALL_LOG")
if [[ -n "${STUB_FAIL_AT:-}" && "$call_count" -eq "$STUB_FAIL_AT" ]]; then
  exit 42
fi
if [[ "$tool" == "python3" && -n "${STUB_STATUS_SEQUENCE:-}" ]]; then
  status_index=0
  for stub_status in $STUB_STATUS_SEQUENCE; do
    status_index=$((status_index + 1))
    if [[ "$status_index" -eq "$call_count" ]]; then
      exit "$stub_status"
    fi
  done
fi
exit 0
"""
            for name in ("python3", "cmp"):
                path = binary / name
                path.write_text(stub, encoding="utf-8")
                path.chmod(0o755)
            harness = root / "harness.sh"
            harness.write_text("""#!/bin/bash
set -euo pipefail
ROOT="$STUB_ROOT"
RECIPE_DIR="$ROOT/ios/FilmCamera/Resources/Recipes"
MAC_LIBRARY="$ROOT/engine/libspektralab_engine.dylib"
MAC_RESOURCES="$ROOT/Mac/EngineResources"
GENERATED_PREVIEW="$STUB_ROOT/Generated/Resources/Preview"
REBAKE_PREVIEW="$STUB_ROOT/Rebake/Resources/Preview"
VALIDATION="$STUB_ROOT/Validation"
source "$CI_RECIPE_STEPS"
"$CI_TEST_FUNCTION"
""", encoding="utf-8")
            environment = os.environ.copy()
            environment.update({
                "PATH": str(binary) + os.pathsep + environment.get("PATH", ""),
                "CALL_LOG": call_log.as_posix(),
                "STUB_ROOT": root.as_posix(),
                "CI_RECIPE_STEPS": STEPS.as_posix(),
                "CI_TEST_FUNCTION": function,
            })
            if fail_at is not None:
                environment["STUB_FAIL_AT"] = str(fail_at)
            if statuses is not None:
                environment["STUB_STATUS_SEQUENCE"] = " ".join(
                    str(status) for status in statuses)
            result = subprocess.run(
                [BASH, harness.as_posix()],
                cwd=ROOT,
                env=environment,
                text=True,
                encoding="utf-8",
                errors="replace",
                capture_output=True,
                check=False,
            )
            lines = call_log.read_text(encoding="utf-8").splitlines()
            return result, lines

    def test_behavior_bake_loop_covers_all_recipes_and_comparisons(self):
        result, lines = self.run_stubbed_shell("ci_bake_all_recipes")
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        expected = []
        for recipe_id in RECIPE_IDS:
            for directory, action in (
                ("Generated/Resources/Preview", "--write"),
                ("Generated/Resources/Preview", "--check"),
                ("Rebake/Resources/Preview", "--write"),
                ("Rebake/Resources/Preview", "--check"),
            ):
                expected.append(("python3", f"{recipe_id}.json", directory, action))
            expected.append((
                "cmp",
                f"Generated/Resources/Preview/{recipe_id}.rgba32f",
                f"Rebake/Resources/Preview/{recipe_id}.rgba32f",
            ))
            expected.append((
                "cmp",
                f"Generated/Resources/Preview/{recipe_id}.json",
                f"Rebake/Resources/Preview/{recipe_id}.json",
            ))
        self.assertEqual(18, len(lines), "\n".join(lines))
        self.assertEqual(len(expected), len(lines))
        for index, (line, markers) in enumerate(zip(lines, expected), start=1):
            with self.subTest(call=index, markers=markers):
                for marker in markers:
                    self.assertIn(marker, line)

    def test_behavior_every_bake_or_cmp_failure_stops_the_pipeline(self):
        for failure_point in range(1, 19):
            with self.subTest(failure_point=failure_point):
                result, lines = self.run_stubbed_shell(
                    "ci_bake_all_recipes", fail_at=failure_point)
                self.assertEqual(42, result.returncode, result.stdout + result.stderr)
                self.assertEqual(
                    failure_point, len(lines),
                    "a later external command ran after failure:\n" + "\n".join(lines),
                )

    def test_behavior_end_to_end_zero_and_partial_three_continue(self):
        result, lines = self.run_stubbed_shell(
            "ci_end_to_end_all_recipes", statuses=(0, 3, 0))
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertEqual(3, len(lines), "\n".join(lines))
        for line, recipe_id in zip(lines, RECIPE_IDS):
            self.assertIn("python3", line)
            self.assertIn(f"{recipe_id}.json", line)
            self.assertIn("--end-to-end", line)

    def test_behavior_end_to_end_real_errors_propagate_and_stop(self):
        for status in (1, 2, 127):
            with self.subTest(status=status):
                result, lines = self.run_stubbed_shell(
                    "ci_end_to_end_all_recipes", statuses=(0, status, 0))
                self.assertEqual(status, result.returncode, result.stdout + result.stderr)
                self.assertEqual(2, len(lines), "\n".join(lines))
                self.assertIn(RECIPE_IDS[1], lines[-1])
                self.assertNotIn(RECIPE_IDS[2], "\n".join(lines))


if __name__ == "__main__":
    unittest.main()
