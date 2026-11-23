#!/usr/bin/env python3
"""Executable source contracts for the Apple-only EngineHarness XCTest."""
import re
import unittest
from pathlib import Path

ENGINE = Path(__file__).resolve().parents[1]
ROOT = ENGINE.parent
SWIFT = ROOT / "ios" / "EngineHarness" / "Tests" / "EngineHarnessTests.swift"


def function_body(source, name):
    match = re.search(r"\bfunc\s+" + re.escape(name) + r"\s*\(", source)
    if not match:
        raise AssertionError(f"missing Swift function {name}")
    start = source.find("{", match.end())
    if start < 0:
        raise AssertionError(f"missing Swift function body {name}")
    depth = 0
    for index in range(start, len(source)):
        if source[index] == "{":
            depth += 1
        elif source[index] == "}":
            depth -= 1
            if depth == 0:
                return source[start + 1:index]
    raise AssertionError(f"unterminated Swift function {name}")


def compact(text):
    return re.sub(r"\s+", " ", text)


def guard_containing(body, needle):
    for match in re.finditer(r"\bguard\b.*?\belse\s*\{.*?\}", body, re.S):
        if needle in compact(match.group(0)):
            return match
    raise AssertionError(f"missing terminating guard containing {needle!r}")


class EngineHarnessContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.source = SWIFT.read_text(encoding="utf-8")
        cls.reference = function_body(cls.source, "testReference864")

    def test_truncated_and_overlong_fixtures_fail_before_input_pointer_use(self):
        guard = guard_containing(self.reference, "input.count == expectedBytes")
        text = compact(guard.group(0))
        self.assertIn("reference.count == expectedBytes", text)
        self.assertRegex(text, r"expectedBytes == (?:11_943_936|11943936)")
        self.assertIn("XCTFail", text)
        self.assertIn("return", text)
        self.assertLess(guard.start(), self.reference.index("input.withUnsafeBytes"))
        self.assertLess(guard.start(), self.reference.index("spk_open"))

    def test_invalid_output_dimensions_or_stride_fail_before_pixel_access(self):
        guard = guard_containing(self.reference, "stride >= width")
        text = compact(guard.group(0))
        self.assertIn("Int(result.width) == width", text)
        self.assertIn("Int(result.height) == height", text)
        self.assertIn("XCTFail", text)
        self.assertIn("return", text)
        self.assertLess(guard.start(), self.reference.index("XCTUnwrap(result.rgba16)"))
        self.assertLess(guard.start(), self.reference.index("reference.withUnsafeBytes"))

    def test_reference_optical_environment_is_scoped_to_reference_engine(self):
        ordinary = function_body(self.source, "withEngine")
        reference = function_body(self.source, "withReferenceEngine")
        smoke = function_body(self.source, "testResourcesAndSafeMath")
        self.assertNotIn("SPK_V2_REFERENCE_OPTICAL", ordinary)
        self.assertNotIn("setenv", ordinary)
        self.assertNotIn("unsetenv", ordinary)
        for token in ("getenv", 'setenv(key, "1", 1)', "defer", "setenv(key, previous, 1)",
                      "unsetenv(key)", "withEngine(body)"):
            self.assertIn(token, compact(reference))
        self.assertLess(reference.index("getenv"), reference.index('setenv(key, "1", 1)'))
        self.assertLess(reference.index("defer"), reference.index("withEngine(body)"))
        self.assertIn("withReferenceEngine", self.reference)
        self.assertIn("withEngine", smoke)
        self.assertNotIn("withReferenceEngine", smoke)

    def test_metadata_is_validated_and_drives_delta_hashes_and_thresholds(self):
        self.assertIn("import CryptoKit", self.source)
        self.assertIn('fixture("reference_864.json")', self.reference)
        self.assertLess(self.reference.index('fixture("reference_864.json")'),
                        self.reference.index('fixture("input_864.rgb32")'))
        for needle in (
            'metadata.encoding == "little-endian float32, row-major RGB"',
            "metadata.width == 1152",
            "metadata.height == 864",
            "metadata.channels == 3",
            "metadata.params",
            "!metadata.outputColorSpace.isEmpty",
            "metadata.floatTolerance.isFinite",
            "metadata.countTolerance.isFinite",
            "metadata.countOutlierFraction.isFinite",
            "metadata.floatTolerance == 3e-5",
            "metadata.countTolerance == 1.0",
            "metadata.countOutlierFraction == 1e-5",
            "isSHA256(metadata.inputSha256)",
            "isSHA256(metadata.referenceSha256)",
        ):
            guard = guard_containing(self.reference, needle)
            self.assertIn("XCTFail", guard.group(0))
            self.assertRegex(guard.group(0), r"\b(return|throw)\b")
        for token in (
            "SHA256.hash(data: input)",
            "SHA256.hash(data: reference)",
            "inputDigest == metadata.inputSha256",
            "referenceDigest == metadata.referenceSha256",
            "encode(metadata.params)",
            "Double(countDelta) > metadata.countTolerance",
            "XCTAssertLessThanOrEqual(maxAbs, metadata.floatTolerance)",
            "XCTAssertLessThanOrEqual(fraction, metadata.countOutlierFraction)",
        ):
            self.assertIn(token, compact(self.reference))
        self.assertNotIn('#"{\\"grain_active', self.reference)

    def test_open_reply_ownership_error_priority_and_nested_output_space(self):
        validate = compact(function_body(self.source, "validateOpenReply"))
        for token in ("JSONSerialization.jsonObject", 'reply["params"]',
                      'params["output_color_space"]', "metadata.outputColorSpace",
                      "XCTFail", "throw"):
            self.assertIn(token, validate)
        self.assertNotIn('reply["output_color_space"]', validate)
        self.assertNotIn("spk_string_free", validate)
        self.assertLess(validate.index("JSONSerialization.jsonObject"),
                        validate.index("metadata.outputColorSpace"))

        reference = compact(self.reference)
        free = "defer { if let openReply { spk_string_free(openReply) } }"
        self.assertIn(free, reference)
        self.assertEqual(reference.count("spk_string_free(openReply)"), 1)
        self.assertIn(
            "session = spk_open(engine, &image, delta, &openReply) } " + free,
            reference,
        )
        opened = reference.index("session = spk_open")
        released = reference.index(free)
        session_guard = reference.index("guard let openedSession = session")
        engine_error = reference.index("spk_last_error", session_guard)
        validated = reference.index("validateOpenReply(openReply, metadata: metadata)")
        self.assertLess(opened, released)
        self.assertLess(released, session_guard)
        self.assertLess(session_guard, engine_error)
        self.assertLess(engine_error, validated)
        self.assertLess(validated, reference.index("spk_render"))


if __name__ == "__main__":
    unittest.main()
