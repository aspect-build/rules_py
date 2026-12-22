"""A Windows venv must work when Bazel delivers its files as regular files.

Remote execution does that, and so does a local build without
`--windows_enable_symlinks`. The test copies its own venv into a second runfiles
tree as regular files, so that it covers this wherever it runs.
"""

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

PROBE = """
import json, os, sys
import cowsay
print(json.dumps({
    "prefix": sys.prefix,
    "base_prefix": sys.base_prefix,
    "executable": sys.executable,
    "stdlib": json.__file__,
    "launcher_env": os.environ.get("__PYVENV_LAUNCHER__"),
    "runfiles_dir": os.environ.get("RUNFILES_DIR"),
}))
"""

# Starts the probe again with `sys.executable`, as multiprocessing and tools do.
NESTED = f"import subprocess, sys; sys.exit(subprocess.call([sys.executable, '-c', {PROBE!r}]))"


def env_without_runfiles(**extra: str) -> dict[str, str]:
    env = {k: v for k, v in os.environ.items() if "RUNFILES" not in k.upper()}
    return {**env, **extra}


def copy_runfiles(venv: Path, destination: Path) -> Path:
    """Mirror the runfiles tree that holds `venv`, with `venv` as regular files."""
    root = next(p for p in venv.parents if p.name.endswith(".runfiles"))
    parts = venv.relative_to(root).parts
    source, target = root, destination
    for part in parts:
        target.mkdir()
        # Junctions, unlike symlinks, need no privilege.
        for entry in source.iterdir():
            if entry.name != part and entry.is_dir():
                subprocess.run(
                    ["cmd", "/c", "mklink", "/J", str(target / entry.name), str(entry)],
                    check=True,
                    stdout=subprocess.DEVNULL,
                )
        source, target = source / part, target / part
    shutil.copytree(source, target, symlinks=False)
    return target


class RegularFilesTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        tmp = tempfile.mkdtemp(dir=os.environ.get("TEST_TMPDIR"))
        cls.other_dir = tempfile.mkdtemp(dir=os.environ.get("TEST_TMPDIR"))
        cls.venv = copy_runfiles(Path(sys.prefix), Path(tmp) / "t.runfiles")

    def probe(self, python: str, code: str, env: dict[str, str]) -> None:
        result = subprocess.run(
            [str(self.venv / "bin" / python), "-c", code],
            cwd=self.other_dir,
            env=env,
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 0, result)
        child = json.loads(result.stdout)
        self.assertTrue(os.path.samefile(child["prefix"], self.venv), child)
        self.assertTrue(
            os.path.samefile(child["executable"], self.venv / "bin" / "python.exe"),
            child,
        )
        self.assertFalse(os.path.samefile(child["base_prefix"], self.venv), child)
        # A Python that can't find its own standard library takes the one of an
        # installed Python from the registry, and would pass everything else.
        self.assertTrue(os.path.samefile(child["stdlib"], json.__file__), child)
        self.assertIsNone(child["launcher_env"])
        # The variable belongs to the caller, as with any other interpreter.
        self.assertEqual(child["runfiles_dir"], env.get("RUNFILES_DIR"))

    def test_bin_entries_are_regular_files(self) -> None:
        for entry in (self.venv / "bin").iterdir():
            self.assertFalse(entry.is_symlink(), entry)

    def test_every_python_name(self) -> None:
        major, minor = sys.version_info[:2]
        names = ["python", "python.exe", f"python{major}", f"python{major}.{minor}"]
        for name in names:
            with self.subTest(name):
                self.probe(name, PROBE, env_without_runfiles())

    def test_sys_executable_in_a_child(self) -> None:
        self.probe("python.exe", NESTED, env_without_runfiles())

    def test_cleared_environment(self) -> None:
        # Windows itself needs SYSTEMROOT to start some programs.
        env = {"SYSTEMROOT": os.environ["SYSTEMROOT"]}
        self.probe("python.exe", NESTED, env)

    def test_environment_names_other_runfiles(self) -> None:
        self.probe(
            "python.exe", NESTED, env_without_runfiles(RUNFILES_DIR=self.other_dir)
        )


if __name__ == "__main__":
    unittest.main()
