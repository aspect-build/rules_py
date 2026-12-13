import os

import coverage
import pytest

# There is no coverage config to hand over under a plain `bazel test`.
pytestmark = pytest.mark.skipif("COVERAGE_MANIFEST" not in os.environ, reason="needs `bazel coverage`")


def test_config_is_handed_to_subprocesses_in_a_file() -> None:
    assert "COVERAGE_PROCESS_CONFIG" not in os.environ
    assert os.path.isfile(os.environ["COVERAGE_PROCESS_START"])


def test_file_holds_the_config_this_process_runs_with() -> None:
    current = coverage.Coverage.current()
    assert current is not None
    ours = current.config
    theirs = coverage.Coverage(config_file=os.environ["COVERAGE_PROCESS_START"]).config

    assert theirs.branch is True
    assert theirs.parallel is True
    assert os.path.isabs(theirs.data_file)
    assert len(theirs.run_omit) == 2000
    for setting in ("branch", "data_file", "parallel", "run_include", "run_omit", "source", "source_pkgs"):
        assert getattr(theirs, setting) == getattr(ours, setting), setting
