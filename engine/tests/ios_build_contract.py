#!/usr/bin/env python3
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ENGINE = Path(__file__).resolve().parents[1]
SCRIPT = ENGINE / "tools" / "build_engine_ios.sh"


class IOSBuildContractTests(unittest.TestCase):
    def test_script_is_valid_bash(self):
        self.assertTrue(SCRIPT.is_file(), f"missing {SCRIPT}")
        subprocess.run([shutil.which("bash") or "bash", "-n", str(SCRIPT)], check=True)

    def test_target_and_safe_math_are_explicit(self):
        text = SCRIPT.read_text(encoding="utf-8")
        for token in (
            "arm64-apple-ios17.0",
            "-mios-version-min=17.0",
            "-fmetal-math-mode=safe",
            "-fmetal-math-fp32-functions=precise",
            "xcrun -sdk iphoneos metal",
            "xcrun -sdk iphoneos metallib",
        ):
            self.assertIn(token, text)

    def test_resources_keep_licences_and_exclude_mac_archives(self):
        text = SCRIPT.read_text(encoding="utf-8")
        for token in (
            "license/LICENSE",
            "license/NOTICE.md",
            "license/SPEKTRAFILM_LICENSE.txt",
            "metal-cpp/LICENSE.txt",
            "--exclude '*.metalar'",
            "--exclude '*.metallib'",
        ):
            self.assertIn(token, text)

    def run_with_fake_apple_tools(self, sources):
        """Exercise script control flow without pretending to build an Apple binary."""
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            tools = root / "engine" / "tools"
            tools.mkdir(parents=True)
            script = tools / SCRIPT.name
            shutil.copy2(SCRIPT, script)
            for directory, name in sources:
                source = root / "engine" / "src" / directory / f"{name}.cpp"
                source.parent.mkdir(parents=True, exist_ok=True)
                source.write_text("// basename contract fixture\n", encoding="utf-8")
            shaders = root / "engine" / "src" / "shaders"
            shaders.mkdir(parents=True)
            (shaders / "fixture.metal").write_text("// fixture\n", encoding="utf-8")
            for relative in (
                "license/LICENSE",
                "license/NOTICE.md",
                "license/SPEKTRAFILM_LICENSE.txt",
                "engine/third_party/metal-cpp/LICENSE.txt",
            ):
                path = root / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text("fixture license\n", encoding="utf-8")

            binary = root / "bin"
            binary.mkdir()
            commands = {
                "xcrun":
                    "#!/bin/bash\n"
                    "if [[ \"$*\" == *\"--show-sdk-path\"* ]]; then echo /tmp; exit 0; fi\n"
                    "if [[ \"$*\" == *\"--find clang++\"* ]]; then echo true; exit 0; fi\n"
                    "if [[ \"$*\" == *\"metal-readobj\"* ]]; then echo 'PlatformMajor: 17'; exit 0; fi\n"
                    "exit 0\n",
                "rsync": "#!/bin/bash\nexit 0\n",
                "git": "#!/bin/bash\necho 'fixture 2026-01-01'\nexit 0\n",
            }
            for name, contents in commands.items():
                path = binary / name
                path.write_text(contents, encoding="utf-8")
                path.chmod(0o755)
            environment = os.environ.copy()
            environment["PATH"] = str(binary) + os.pathsep + environment.get("PATH", "")
            return subprocess.run(
                [shutil.which("bash") or "bash", str(script)],
                cwd=root,
                env=environment,
                text=True,
                capture_output=True,
                check=False,
            )

    def test_duplicate_source_basenames_are_rejected_before_compilation(self):
        text = SCRIPT.read_text(encoding="utf-8")
        self.assertIn('o="$obj/$(basename "$src" .cpp).o"', text)
        result = self.run_with_fake_apple_tools((("core", "duplicate"), ("gpu", "duplicate")))
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("duplicate source basename", result.stderr)
        self.assertNotIn("static lib ->", result.stdout)

    def test_unique_source_basenames_build_without_empty_name_array_expansion(self):
        text = SCRIPT.read_text(encoding="utf-8")
        self.assertNotIn('for previous in "${source_names[@]}"', text)
        self.assertIn("${#source_names[@]}", text)
        result = self.run_with_fake_apple_tools((("core", "unique"), ("gpu", "distinct")))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("static lib ->", result.stdout)
        self.assertIn("resources  ->", result.stdout)


if __name__ == "__main__":
    unittest.main()
