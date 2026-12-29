"""An interpreter repository with `stdlib_bytecode` holds the bytecode of its
standard library, and that bytecode is the same whichever host compiled it."""

import hashlib
import importlib.util
import os
import re
import unittest

# PEP 552: hash-based bytecode that Python never checks against its source.
_UNCHECKED_HASH = 0b01

_FILE = re.compile(r"[^/]*(python_3_10_x86_64_(?:unknown_linux_gnu|pc_windows_msvc))/(.*)")
_PIP = re.compile(r"site-packages/|(bin|Scripts)/pip")

# To update: the digests the failing test prints, on any host.
_DIGESTS = {
    "python_3_10_x86_64_unknown_linux_gnu": "396767ed54785b4b1ebbfc2085693e36e8f312f7e4d5a97256615a5576b15d55",
    "python_3_10_x86_64_pc_windows_msvc": "a437b7456db6bdb6abd1c54bec7e595ed4b8bf95a0d2f1a0996eecf51df7da4f",
}


def _runfiles() -> "dict[str, str]":
    """Maps each runfiles path to the file it names."""
    manifest = os.environ.get("RUNFILES_MANIFEST_FILE")
    if manifest:
        with open(manifest) as f:
            return dict(line.rstrip("\n").split(" ", 1) for line in f if " " in line)
    root = os.environ["TEST_SRCDIR"]
    runfiles = {}
    for dirpath, _, filenames in os.walk(root):
        for name in filenames:
            target = os.path.join(dirpath, name)
            runfiles[os.path.relpath(target, root).replace(os.sep, "/")] = target
    return runfiles


def _read(path: str) -> bytes:
    with open(path, "rb") as f:
        return f.read()


class StdlibBytecodeTest(unittest.TestCase):
    def setUp(self) -> None:
        self.repos: "dict[str, dict[str, str]]" = {name: {} for name in _DIGESTS}
        for path, target in _runfiles().items():
            match = _FILE.fullmatch(path)
            if match:
                self.repos[match[1]][match[2]] = target

    def test_bytecode_is_beside_the_source(self) -> None:
        for name, stdlib in [("python_3_10_x86_64_unknown_linux_gnu", "lib/python3.10"), ("python_3_10_x86_64_pc_windows_msvc", "Lib")]:
            files = self.repos[name]
            for module in ["os", "json/decoder", "encodings/utf_8"]:
                package, _, stem = f"{stdlib}/{module}".rpartition("/")
                self.assertIn(f"{stdlib}/{module}.py", files)
                bytecode = _read(files[f"{package}/__pycache__/{stem}.cpython-310.pyc"])
                self.assertEqual(int.from_bytes(bytecode[4:8], "little"), _UNCHECKED_HASH)

    def test_own_interpreter_has_bytecode(self) -> None:
        bytecode = _read(importlib.util.cache_from_source(os.__file__))
        self.assertEqual(int.from_bytes(bytecode[4:8], "little"), _UNCHECKED_HASH)

    def test_same_bytecode_on_every_host(self) -> None:
        digests = {}
        for name, files in self.repos.items():
            digest = hashlib.sha256()
            for path in sorted(files):
                if path.endswith(".pyc"):
                    digest.update(path.encode() + b"\0" + hashlib.sha256(_read(files[path])).digest())
            digests[name] = digest.hexdigest()
        self.assertEqual(digests, _DIGESTS)

    def test_no_bundled_pip(self) -> None:
        for name, files in self.repos.items():
            self.assertEqual([path for path in files if _PIP.search(path)], [], name)


if __name__ == "__main__":
    unittest.main()
