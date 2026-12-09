"""With --@rules_py//py:precompile=pycache, the interpreter's standard library
ships bytecode compiled in a build action; without it, none."""

import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

# PEP 552: hash-based bytecode that Python never checks against its source.
_UNCHECKED_HASH = 0b01

# The standard library's directory in the interpreter's repository.
_STDLIB = re.compile(r"[^/]+/(Lib|lib/python3\.\d+t?)/")


def _runfiles() -> dict[str, str]:
    """Maps each runfiles path to the file it names."""
    manifest = os.environ.get("RUNFILES_MANIFEST_FILE")
    if manifest:
        runfiles = {}
        with open(manifest) as f:
            for line in f:
                path, _, target = line.rstrip("\n").partition(" ")
                runfiles[path] = target
        return runfiles
    root = os.environ["TEST_SRCDIR"]
    runfiles = {}
    for dirpath, _, filenames in os.walk(root):
        for name in filenames:
            target = os.path.join(dirpath, name)
            runfiles[os.path.relpath(target, root).replace(os.sep, "/")] = target
    return runfiles


class PrecompiledStdlibTest(unittest.TestCase):
    def test_stdlib_bytecode_is_unchecked_hash(self) -> None:
        # The interpreter's own paths resolve to the fetched repository, which
        # has every file, so look at the interpreter's files in the runfiles.
        bytecode = {}
        for path, target in _runfiles().items():
            if _STDLIB.match(path) and "/__pycache__/" in path and path.endswith(".pyc"):
                bytecode[_STDLIB.sub("", path, count=1)] = target
        if os.environ.get("PRECOMPILE") != "pycache":
            self.assertEqual(bytecode, {})
            return
        self.assertIn(f"__pycache__/os.{sys.implementation.cache_tag}.pyc", bytecode)
        for path, target in bytecode.items():
            with open(target, "rb") as f:
                flags = int.from_bytes(f.read(8)[4:8], "little")
            self.assertEqual(flags, _UNCHECKED_HASH, path)

    @unittest.skipUnless(os.environ.get("PRECOMPILE") == "pycache", "needs the bytecode")
    def test_interpreter_of_real_files_loads_the_bytecode(self) -> None:
        # With symlinked runfiles CPython resolves its executable to the
        # fetched repository and never sees this bytecode. Copied as real
        # files, as in an image layer or on an executor that materializes its
        # inputs, the interpreter's prefix is the copy, beside the bytecode.
        repos = {path.split("/", 1)[0] for path in _runfiles() if _STDLIB.match(path)}
        self.assertEqual(len(repos), 1, repos)
        repo = repos.pop()
        root = os.environ.get("RUNFILES_DIR") or os.environ["TEST_SRCDIR"]
        copy = os.path.join(tempfile.mkdtemp(dir=os.environ.get("TEST_TMPDIR")), repo)
        shutil.copytree(os.path.join(root, repo), copy, symlinks=False, ignore_dangling_symlinks=True)
        executable = os.path.join(copy, "bin", "python3")
        probe = (
            "import json, os, sys; "
            "c = json.__spec__.cached; "
            "print(sys.base_prefix); print(c); print(os.path.isfile(c))"
        )
        base_prefix, cached, exists = subprocess.run(
            [executable, "-I", "-B", "-c", probe],
            check=True,
            capture_output=True,
            text=True,
        ).stdout.splitlines()
        self.assertTrue(base_prefix.startswith(copy), base_prefix)
        self.assertTrue(cached.startswith(base_prefix), cached)
        self.assertEqual(exists, "True", cached)
        with open(cached, "rb") as f:
            flags = int.from_bytes(f.read(8)[4:8], "little")
        self.assertEqual(flags, _UNCHECKED_HASH, cached)


if __name__ == "__main__":
    unittest.main()
