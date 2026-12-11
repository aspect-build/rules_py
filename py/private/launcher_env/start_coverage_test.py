"""start_coverage() must not start coverage.py for an empty instrumentation manifest."""

import os
import sys
import tempfile
import unittest
from unittest import mock

import rules_py_launcher_env


class StartCoverageTest(unittest.TestCase):
    def setUp(self) -> None:
        self.coverage = mock.MagicMock()
        modules = {
            "coverage": self.coverage,
            "coverage.exceptions": self.coverage.exceptions,
            "coverage.files": self.coverage.files,
        }
        patcher = mock.patch.dict(sys.modules, modules)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.coverage.Coverage.return_value.config.serialize.return_value = "{}"
        self.tmpdir = tempfile.mkdtemp(dir=os.environ.get("TEST_TMPDIR"))

    def start_coverage(self, manifest: str) -> object:
        path = os.path.join(self.tmpdir, "manifest")
        with open(path, "w") as f:
            f.write(manifest)
        env = {"COVERAGE_MANIFEST": path}
        with mock.patch.dict(os.environ, env):
            os.environ.pop("COVERAGE_RCFILE", None)
            os.environ.pop("COVERAGE_PROCESS_CONFIG", None)
            cov = rules_py_launcher_env.start_coverage(self.tmpdir)
            self.process_config = os.environ.get("COVERAGE_PROCESS_CONFIG")
            return cov

    def test_empty_manifest_skips_coverage(self) -> None:
        self.assertIsNone(self.start_coverage(""))
        self.coverage.Coverage.assert_not_called()
        self.assertIsNone(self.process_config)

    def test_blank_lines_manifest_skips_coverage(self) -> None:
        self.assertIsNone(self.start_coverage("\n  \n\n"))
        self.coverage.Coverage.assert_not_called()

    def test_manifest_entries_start_coverage(self) -> None:
        self.coverage.files.abs_file.side_effect = lambda p: (
            "/abs/" + os.path.basename(p)
        )
        cov = self.start_coverage("pkg/a.py\n\npkg/b.py\n")
        self.assertIs(cov, self.coverage.Coverage.return_value)
        self.assertEqual(
            ["/abs/a.py", "/abs/b.py"],
            self.coverage.Coverage.call_args.kwargs["include"],
        )
        self.assertIs(True, self.coverage.Coverage.call_args.kwargs["data_suffix"])
        self.coverage.Coverage.return_value.start.assert_called_once_with()
        self.assertEqual("{}", self.process_config)

    def test_oversized_process_config_is_not_exported(self) -> None:
        # One past the longest NAME=value string a child can be started with.
        limit = rules_py_launcher_env._max_env_string_size()
        fits = "x" * (limit - len("COVERAGE_PROCESS_CONFIG=") - 1)
        serialize = self.coverage.Coverage.return_value.config.serialize

        serialize.return_value = fits
        self.start_coverage("pkg/a.py\n")
        self.assertEqual(fits, self.process_config)

        serialize.return_value = fits + "x"
        cov = self.start_coverage("pkg/a.py\n")
        self.assertIs(cov, self.coverage.Coverage.return_value)
        self.assertIsNone(self.process_config)


if __name__ == "__main__":
    unittest.main()
