import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


def _find_binary(name: str) -> Path:
    base = Path(__file__).parent
    for candidate in (base / name, base / f"{name}.exe"):
        if candidate.is_file():
            return candidate
    raise AssertionError(f"binary not found next to {__file__}: {name}")


class VirtualEnvAbsoluteTest(unittest.TestCase):
    def test_py_test_virtual_env_is_absolute_and_survives_chdir(self) -> None:
        venv = os.environ.get("VIRTUAL_ENV")
        self.assertIsNotNone(venv)
        assert venv is not None
        self.assertTrue(os.path.isabs(venv), f"expected absolute VIRTUAL_ENV, got {venv!r}")
        self.assertEqual(venv, sys.prefix)

        rel_python = os.path.relpath(sys.executable, sys.prefix)
        old_cwd = os.getcwd()
        with tempfile.TemporaryDirectory() as tmpdir:
            os.chdir(tmpdir)
            try:
                python_via_venv = Path(os.environ["VIRTUAL_ENV"]) / rel_python
                self.assertTrue(python_via_venv.is_file(), f"missing {python_via_venv}")
                result = subprocess.run(
                    [str(python_via_venv), "-c", "import os; print(os.environ['VIRTUAL_ENV'])"],
                    cwd=tmpdir,
                    capture_output=True,
                    text=True,
                    check=True,
                )
                self.assertEqual(result.stdout.strip(), sys.prefix)
            finally:
                os.chdir(old_cwd)

    def _assert_direct_binary_sets_virtual_env(self, binary_name: str, expected_suffix: str) -> None:
        binary = _find_binary(binary_name)
        env = {k: v for k, v in os.environ.items() if k != "VIRTUAL_ENV"}
        with tempfile.TemporaryDirectory() as tmpdir:
            result = subprocess.run(
                [str(binary)],
                cwd=tmpdir,
                env=env,
                capture_output=True,
                text=True,
                check=True,
            )
        payload = json.loads(result.stdout.strip())
        venv = payload["virtual_env"]
        self.assertIsNotNone(venv, "expected VIRTUAL_ENV even when invoked without bazel run")
        self.assertTrue(os.path.isabs(venv), f"expected absolute VIRTUAL_ENV, got {venv!r}")
        self.assertEqual(venv, payload["sys_prefix"])
        self.assertTrue(Path(venv).is_dir(), f"VIRTUAL_ENV is not a directory: {venv!r}")
        self.assertTrue(
            Path(venv).as_posix().endswith(expected_suffix),
            f"expected {venv!r} to end with {expected_suffix!r}",
        )

    def test_direct_binary_without_bazel_run_sets_absolute_virtual_env(self) -> None:
        self._assert_direct_binary_sets_virtual_env(
            "print_virtual_env_bin",
            "/py/tests/py-test/._print_virtual_env_bin.venv",
        )

    def test_direct_exposed_binary_without_bazel_run_sets_absolute_virtual_env(self) -> None:
        self._assert_direct_binary_sets_virtual_env(
            "print_virtual_env_exposed_bin",
            "/py/tests/py-test/.print_virtual_env_exposed_bin.venv",
        )

    def test_nested_binary_overrides_parent_virtual_env(self) -> None:
        binary = _find_binary("print_virtual_env_bin")
        with tempfile.TemporaryDirectory() as tmpdir:
            result = subprocess.run(
                [str(binary)],
                cwd=tmpdir,
                capture_output=True,
                text=True,
                check=True,
            )
        payload = json.loads(result.stdout.strip())
        self.assertEqual(payload["virtual_env"], payload["sys_prefix"])
        self.assertNotEqual(payload["virtual_env"], os.environ.get("VIRTUAL_ENV"))


if __name__ == "__main__":
    unittest.main()
