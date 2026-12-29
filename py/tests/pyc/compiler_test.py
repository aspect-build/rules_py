"""pyc_compile.py refuses bytecode the target runtime could not load, and
compiles a standard library in place."""

import marshal
import os
import subprocess
import sys
import tempfile
import unittest
from typing import Dict, Tuple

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


def compile_stdlib(sources: Dict[str, str], *preload: str) -> Dict[str, bytes]:
    """Compiles `sources` as a standard library in `lib`; returns the bytecode files."""
    with tempfile.TemporaryDirectory() as tmp:
        for path, content in sources.items():
            os.makedirs(os.path.dirname(os.path.join(tmp, path)), exist_ok=True)
            with open(os.path.join(tmp, path), "w") as f:
                f.write(content)
        run = "import runpy, sys{}; del sys.argv[0]; runpy.run_path(sys.argv[0], run_name='__main__')"
        subprocess.run(
            [sys.executable, "-S", "-B", "-c", run.format("".join(", " + name for name in preload)),
             os.path.abspath(COMPILER), "--invalidation-mode", "unchecked-hash",
             "--expect-version", "{}.{}".format(*sys.version_info[:2]),
             "--stdlib", "lib", "--exclude", "lib/feature/**"],
            check=True,
            cwd=tmp,
            env=dict(os.environ, PYTHONHASHSEED="0"),
        )
        bytecode = {}
        for dirpath, _, filenames in os.walk(tmp):
            for name in filenames:
                if name.endswith(".pyc"):
                    path = os.path.join(dirpath, name)
                    with open(path, "rb") as pyc:
                        bytecode[os.path.relpath(path, tmp).replace(os.sep, "/")] = pyc.read()
        return bytecode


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

    def test_syntax_error(self) -> None:
        result, written = compile_source("def broken(:\n", "{}.{}".format(*sys.version_info[:2]))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("SyntaxError", result.stderr)
        self.assertIn("mod.py", result.stderr)
        self.assertFalse(written)

    def test_stdlib(self) -> None:
        tag = sys.implementation.cache_tag
        bytecode = compile_stdlib({
            "lib/mod.py": "x = 1\n",
            "lib/__pycache__/stale.{}.pyc".format(tag): "",
            "lib/package/__init__.py": "",
            "lib/package/tests/case.py": "",
            "lib/feature/mod.py": "",
            "lib/site-packages/pip.py": "",
        })
        self.assertEqual(sorted(bytecode), [
            "lib/__pycache__/mod.{}.pyc".format(tag),
            "lib/package/__pycache__/__init__.{}.pyc".format(tag),
        ])
        code = marshal.loads(bytecode["lib/__pycache__/mod.{}.pyc".format(tag)][16:])
        self.assertEqual(code.co_filename, "lib/mod.py")

    def test_stdlib_does_not_depend_on_loaded_modules(self) -> None:
        # Names that only one of these modules uses too.
        names = "def JSONDecoder(object_pairs_hook, namespaceURI, documentElement): pass\n"
        self.assertEqual(
            compile_stdlib({"lib/mod.py": names}),
            compile_stdlib({"lib/mod.py": names}, "json", "xml.dom.minidom"),
        )


if __name__ == "__main__":
    unittest.main()
