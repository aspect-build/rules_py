"""py_pytest_test runs sourceless targets as pycache: pytest needs the sources."""

import importlib.util
import os


def test_runs_from_source_with_bytecode_beside_it() -> None:
    assert __file__.endswith("pytest_sourceless_test.py"), __file__
    cached = importlib.util.cache_from_source(__file__)
    assert os.path.isfile(cached), cached
