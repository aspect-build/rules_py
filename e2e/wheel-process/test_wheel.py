"""Exercise wheel processing through both //py:wheel_process.bzl and //py:experimental.bzl."""

from email.parser import Parser
import os
from pathlib import Path
import unittest
from zipfile import ZipFile

from python.runfiles import runfiles


class WheelProcessTest(unittest.TestCase):
    def _assert_wheel_dir(self, env_var: str) -> None:
        resolver = runfiles.Create()
        assert resolver is not None
        directory = resolver.Rlocation(os.environ[env_var])
        assert directory is not None
        wheels = list(Path(directory).glob("*.whl"))
        self.assertEqual(len(wheels), 1)
        self.assertEqual(wheels[0].name, "toy_answer-1.0.0-py3-none-any.whl")
        with ZipFile(wheels[0]) as wheel:
            sources = [name for name in wheel.namelist() if name.endswith("answer.py")]
            self.assertEqual(len(sources), 1)
            self.assertEqual(wheel.read(sources[0]), b"ANSWER = 42\n")
            metadata = [
                name for name in wheel.namelist() if name.endswith(".dist-info/WHEEL")
            ]
            self.assertEqual(len(metadata), 1)
            message = Parser().parsestr(wheel.read(metadata[0]).decode())
            self.assertEqual(message.get_all("Tag"), ["py3-none-any"])

    def test_processed_wheel(self) -> None:
        self._assert_wheel_dir("WHEEL_DIST")

    def test_experimental_reexport(self) -> None:
        self._assert_wheel_dir("WHEEL_DIST_EXPERIMENTAL")
