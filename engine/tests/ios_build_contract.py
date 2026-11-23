#!/usr/bin/env python3
import shutil
import subprocess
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


if __name__ == "__main__":
    unittest.main()
