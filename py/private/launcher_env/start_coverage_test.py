"""start_coverage() must not start coverage.py for an empty instrumentation manifest."""

import os
import sys
import tempfile
import tomllib
import types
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

    def start_coverage(self, manifest: str, **env: str) -> object:
        path = os.path.join(self.tmpdir, "manifest")
        with open(path, "w") as f:
            f.write(manifest)
        env = {"COVERAGE_MANIFEST": path, **env}
        with mock.patch.dict(os.environ, env):
            os.environ.pop("COVERAGE_RCFILE", None)
            if "RULES_PY_COVERAGE_BRANCH" not in env:
                os.environ.pop("RULES_PY_COVERAGE_BRANCH", None)
            if "COVERAGE_PROCESS_CONFIG" not in env:
                os.environ.pop("COVERAGE_PROCESS_CONFIG", None)
            os.environ.pop("COVERAGE_PROCESS_START", None)
            if "COVERAGE_FILE" not in env:
                os.environ.pop("COVERAGE_FILE", None)
            cov = rules_py_launcher_env.start_coverage(self.tmpdir)
            self.process_config = os.environ.get("COVERAGE_PROCESS_CONFIG")
            self.process_start = os.environ.get("COVERAGE_PROCESS_START")
            self.coverage_file = os.environ.get("COVERAGE_FILE")
            return cov

    def oversize_process_config(self, **settings: object) -> None:
        """Make the config too large for the environment, holding `settings`."""
        config = self.coverage.Coverage.return_value.config
        config.serialize.return_value = "x" * rules_py_launcher_env._max_env_string_size()
        config.deserialize.return_value = types.SimpleNamespace(
            CONFIG_FILE_OPTIONS=(
                ("run_include", "run:include", "list"),
                ("branch", "run:branch", "boolean"),
                ("core", "run:core"),
                ("_crash", "run:_crash"),
                ("fail_under", "report:fail_under", "float"),
            ),
            **{
                "run_include": ["/abs/a.py"],
                "branch": True,
                "core": None,
                "_crash": "x",
                "fail_under": 0.0,
                "paths": {},
                "plugin_options": {},
                **settings,
            },
        )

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

    def test_branch_is_left_to_the_coverage_config_by_default(self) -> None:
        self.start_coverage("pkg/a.py\n")
        self.assertIsNone(self.coverage.Coverage.call_args.kwargs["branch"])
        self.start_coverage("pkg/a.py\n", RULES_PY_COVERAGE_BRANCH="0")
        self.assertIsNone(self.coverage.Coverage.call_args.kwargs["branch"])

    def test_branch_env_turns_branch_measurement_on(self) -> None:
        self.start_coverage("pkg/a.py\n", RULES_PY_COVERAGE_BRANCH="1")
        self.assertIs(True, self.coverage.Coverage.call_args.kwargs["branch"])

    def test_process_config_that_fits_is_exported(self) -> None:
        # One past the longest NAME=value string a child can be started with.
        limit = rules_py_launcher_env._max_env_string_size()
        fits = "x" * (limit - len("COVERAGE_PROCESS_CONFIG=") - 1)
        serialize = self.coverage.Coverage.return_value.config.serialize

        serialize.return_value = fits
        self.start_coverage("pkg/a.py\n")
        self.assertEqual(fits, self.process_config)
        self.assertIsNone(self.process_start)

        self.oversize_process_config()
        serialize.return_value = fits + "x"
        # One left by an earlier call would take precedence over the file.
        self.start_coverage("pkg/a.py\n", COVERAGE_PROCESS_CONFIG=fits)
        self.assertIsNone(self.process_config)
        self.assertIsNotNone(self.process_start)

    def test_oversized_process_config_is_written_to_a_file(self) -> None:
        self.oversize_process_config(
            run_include=["/abs/a.py", '/abs/$b "c"\\\x7f\u00e9.py'],
            paths={"src": ["src/", "$HOME/src"], "\U0001f40d": []},
            plugin_options={"some.plugin": {"option": "$value"}},
        )
        cov = self.start_coverage("pkg/a.py\n")
        self.assertIs(cov, self.coverage.Coverage.return_value)
        self.assertIsNone(self.process_config)
        self.coverage.Coverage.return_value.config.deserialize.assert_called_once_with(
            self.coverage.Coverage.return_value.config.serialize.return_value
        )

        process_start = self.process_start
        assert process_start is not None
        self.assertEqual(os.path.abspath(os.environ["TEST_TMPDIR"]), os.path.dirname(process_start))
        with open(process_start, "rb") as f:
            written = tomllib.load(f)
        # `$` is doubled where coverage expands variables: everywhere but a plugin's options.
        self.assertEqual(
            {
                "run": {"include": ["/abs/a.py", '/abs/$$b "c"\\\x7f\u00e9.py'], "branch": True},
                "report": {"fail_under": 0.0},
                "paths": {"src": ["src/", "$$HOME/src"], "\U0001f40d": []},
                "some": {"plugin": {"option": "$value"}},
            },
            written["tool"]["coverage"],
        )

    def test_coverage_file_names_the_data_file_in_use_for_a_config_file(self) -> None:
        # Coverage applies COVERAGE_FILE over a config file, but not over COVERAGE_PROCESS_CONFIG.
        get_option = self.coverage.Coverage.return_value.get_option
        get_option.side_effect = {"run:data_file": "rel/in-use"}.get

        self.start_coverage("pkg/a.py\n", COVERAGE_FILE="rel/named")
        self.assertEqual("rel/named", self.coverage_file)

        self.oversize_process_config()
        self.start_coverage("pkg/a.py\n", COVERAGE_FILE="rel/named")
        self.assertEqual(os.path.abspath("rel/in-use"), self.coverage_file)

        # Coverage ignores an empty one.
        self.start_coverage("pkg/a.py\n", COVERAGE_FILE="")
        self.assertEqual("", self.coverage_file)

        self.start_coverage("pkg/a.py\n")
        self.assertIsNone(self.coverage_file)

    def test_oversized_process_config_that_cannot_be_written_is_not_exported(self) -> None:
        unwritable = {
            "a setting with no TOML form": {"run_include": [{"nested": "table"}]},
            "a string that is not Unicode": {"run_include": ["/abs/\udcff.py"]},
            "a plugin name that is no table name": {"plugin_options": {"a plugin": {}}},
            "a plugin name coverage would not look up": {"plugin_options": {'a."b.c"': {}}},
            "a plugin named like a section": {"plugin_options": {"run": {}}},
        }
        for reason, settings in unwritable.items():
            with self.subTest(reason):
                self.oversize_process_config(**settings)
                cov = self.start_coverage("pkg/a.py\n")
                self.assertIs(cov, self.coverage.Coverage.return_value)
                self.assertIsNone(self.process_config)
                self.assertIsNone(self.process_start)

    def test_oversized_process_config_is_not_exported_without_a_test_tmpdir(self) -> None:
        self.oversize_process_config()
        with mock.patch.dict(os.environ):
            del os.environ["TEST_TMPDIR"]
            self.start_coverage("pkg/a.py\n")
        self.assertIsNone(self.process_config)
        self.assertIsNone(self.process_start)


if __name__ == "__main__":
    unittest.main()
