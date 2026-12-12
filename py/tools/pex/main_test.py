import json
import os
import subprocess
import sys
import unittest
from pathlib import Path

_MAIN_PY = Path(__file__).with_name("main.py")

_HARNESS = r"""
import json
import multiprocessing
import os
import platform
import runpy
import shutil
import subprocess
import sys
import sysconfig
import tempfile
import zipfile

main_py, mode, version_banner, in_process_env_json = sys.argv[1:5]

if mode == "windows":
    if os.name != "nt":
        sysconfig.get_config_vars()
        sys.platform = "win32"
        from pex.vendor._vendored.appdirs import appdirs

        appdirs._get_win_folder = lambda *args, **kwargs: tempfile.gettempdir()
        os.name = "nt"
        if hasattr(os, "uname"):
            delattr(os, "uname")
        platform.win32_ver = lambda *args, **kwargs: ("11", "10.0.26100", "", "")
    if version_banner:
        sys.version = version_banner
    platform._wmi = None
    platform._uname_cache = None

if in_process_env_json:
    os.environ.update(json.loads(in_process_env_json))

sys.argv = [main_py, "--help"]
try:
    runpy.run_path(main_py, run_name="__main__")
except SystemExit as exc:
    if exc.code != 0:
        raise

from pex.sysconfig import SysPlatform

print(
    json.dumps(
        {
            "processor_architecture": os.environ.get("PROCESSOR_ARCHITECTURE"),
            "processor_architew6432": os.environ.get("PROCESSOR_ARCHITEW6432"),
            "platform_name": SysPlatform.CURRENT.value,
        }
    )
)
"""


def _run_main(
    *,
    mode: str,
    version_banner: str = "",
    extra_env: dict[str, str] | None = None,
    in_process_env: dict[str, str] | None = None,
) -> subprocess.CompletedProcess[str]:
    env = {
        k: v
        for k, v in os.environ.items()
        if k.upper() not in ("PROCESSOR_ARCHITECTURE", "PROCESSOR_ARCHITEW6432")
    }
    if extra_env:
        env.update(extra_env)
    return subprocess.run(
        [
            sys.executable,
            "-c",
            _HARNESS,
            str(_MAIN_PY),
            mode,
            version_banner,
            json.dumps(in_process_env) if in_process_env else "",
        ],
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )


class PexMainWindowsMachineTest(unittest.TestCase):
    def test_windows_amd64_succeeds_without_processor_architecture_or_wmi(self) -> None:
        result = _run_main(
            mode="windows",
            version_banner="3.13.3 (main) [MSC v.1942 64 bit (AMD64)]",
        )
        self.assertEqual(result.returncode, 0, msg=result.stderr)
        payload = json.loads(result.stdout.splitlines()[-1])
        self.assertEqual(payload["processor_architecture"], "AMD64")
        self.assertEqual(payload["platform_name"], "windows-x86_64")

    def test_windows_arm64_succeeds_without_processor_architecture_or_wmi(self) -> None:
        result = _run_main(
            mode="windows",
            version_banner="3.13.3 (main) [MSC v.1942 64 bit (ARM64)]",
        )
        self.assertEqual(result.returncode, 0, msg=result.stderr)
        payload = json.loads(result.stdout.splitlines()[-1])
        self.assertEqual(payload["processor_architecture"], "ARM64")
        self.assertEqual(payload["platform_name"], "windows-aarch64")

    def test_windows_preserves_existing_processor_architecture(self) -> None:
        result = _run_main(
            mode="windows",
            version_banner="3.13.3 (main) [MSC v.1942 64 bit (AMD64)]",
            extra_env={"PROCESSOR_ARCHITECTURE": "ARM64"},
        )
        self.assertEqual(result.returncode, 0, msg=result.stderr)
        payload = json.loads(result.stdout.splitlines()[-1])
        self.assertEqual(payload["processor_architecture"], "ARM64")
        self.assertEqual(payload["platform_name"], "windows-aarch64")

    def test_windows_preserves_existing_processor_architew6432(self) -> None:
        result = _run_main(
            mode="windows",
            version_banner="3.13.3 (main) [MSC v.1942 64 bit (AMD64)]",
            in_process_env={"PROCESSOR_ARCHITEW6432": "ARM64"},
        )
        self.assertEqual(result.returncode, 0, msg=result.stderr)
        payload = json.loads(result.stdout.splitlines()[-1])
        self.assertIsNone(payload["processor_architecture"])
        self.assertEqual(payload["processor_architew6432"], "ARM64")
        self.assertEqual(payload["platform_name"], "windows-aarch64")

    def test_non_windows_leaves_processor_architecture_unset(self) -> None:
        if os.name == "nt":
            self.skipTest("POSIX-only assertion")
        result = _run_main(mode="native")
        self.assertEqual(result.returncode, 0, msg=result.stderr)
        payload = json.loads(result.stdout.splitlines()[-1])
        self.assertIsNone(payload["processor_architecture"])


if __name__ == "__main__":
    unittest.main()
