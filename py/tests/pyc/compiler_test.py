"""pyc_compile.py refuses bytecode the target runtime could not load."""

import os
import subprocess
import sys
import tempfile
import unittest
from typing import Tuple

COMPILER = "py/private/pyc_compile.py"


def compile_source(source: str, expect_version: str) -> Tuple[subprocess.CompletedProcess[str], bool]:
    with tempfile.TemporaryDirectory() as tmp:
        src = os.path.join(tmp, "mod.py")
        with open(src, "w") as f:
            f.write(source)
        out = os.path.join(tmp, "mod.pyc")
        result = subprocess.run(
            [sys.executable, COMPILER, "--invalidation-mode", "unchecked-hash",
             "--expect-version", expect_version, src, "mod.py", out],
            capture_output=True,
            text=True,
        )
        return result, os.path.exists(out)


class CompilerTest(unittest.TestCase):
    def test_matching_version(self) -> None:
        result, written = compile_source("x = 1\n", "{}.{}".format(*sys.version_info[:2]))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(written)

    def test_other_minor_version(self) -> None:
        result, written = compile_source("x = 1\n", "3.{}".format(sys.version_info.minor + 1))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("would not load there", result.stderr)
        self.assertFalse(written)

    def test_prerelease_target(self) -> None:
        expected = "{}.{}.0rc1".format(*sys.version_info[:2])
        result, written = compile_source("x = 1\n", expected)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(expected, result.stderr)
        self.assertFalse(written)

    def test_every_output_gets_the_same_bytecode(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            src = os.path.join(tmp, "mod.py")
            with open(src, "w") as f:
                f.write("x = 1\n")
            outs = [os.path.join(tmp, "__pycache__.pyc"), os.path.join(tmp, "mod.pyc")]
            result = subprocess.run(
                [sys.executable, COMPILER, "--invalidation-mode", "unchecked-hash",
                 "--expect-version", "{}.{}".format(*sys.version_info[:2]), src, "mod.py", *outs],
                capture_output=True,
                text=True,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            contents = []
            for out in outs:
                with open(out, "rb") as f:
                    contents.append(f.read())
            self.assertTrue(contents[0])
            self.assertEqual(contents[0], contents[1])

    def test_manifest_compiles_multiple_sources(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            a_src = os.path.join(tmp, "a.py")
            b_src = os.path.join(tmp, "b.py")
            a_out = os.path.join(tmp, "a.pyc")
            b_out = os.path.join(tmp, "b.pyc")
            manifest = os.path.join(tmp, "manifest.txt")
            with open(a_src, "w") as f:
                f.write("a = 1\n")
            with open(b_src, "w") as f:
                f.write("b = 2\n")
            with open(manifest, "w") as f:
                f.write("\n".join([a_src, "a.py", a_out, b_src, "b.py", b_out]) + "\n")
            result = subprocess.run(
                [sys.executable, COMPILER, "--invalidation-mode", "unchecked-hash",
                 "--expect-version", "{}.{}".format(*sys.version_info[:2]), "--manifest", manifest],
                capture_output=True,
                text=True,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertTrue(os.path.getsize(a_out) > 0)
            self.assertTrue(os.path.getsize(b_out) > 0)

    def test_syntax_error(self) -> None:
        result, written = compile_source("def broken(:\n", "{}.{}".format(*sys.version_info[:2]))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("SyntaxError", result.stderr)
        self.assertIn("mod.py", result.stderr)
        self.assertFalse(written)


if __name__ == "__main__":
    unittest.main()
