import os
import sys
from pathlib import Path


def test_env(env: str, expected: str) -> None:
    assert env in os.environ, f"Expected environ to have key '{env}'"

    _actual = os.environ.get(env)
    assert _actual == expected, f"Expected environ key '{env}' to equal '{expected}', but got '{_actual}'"


test_env('ONE', 'un')
test_env('TWO', 'deux')
test_env('LOCATION', "py/tests/py-test/test_env_vars.py")
test_env('DEFINE', "SOME_VALUE")
test_env('BAZEL_TARGET', "//py/tests/py-test:test_env_vars")
test_env('BAZEL_WORKSPACE', "_main")
test_env('BAZEL_TARGET_NAME', "test_env_vars")

_venv = os.environ.get("VIRTUAL_ENV")
assert _venv is not None and os.path.isabs(_venv), f"Expected absolute VIRTUAL_ENV, got '{_venv}'"
assert _venv == sys.prefix, f"Expected VIRTUAL_ENV '{sys.prefix}', but got '{_venv}'"
assert Path(_venv).as_posix().endswith("/py/tests/py-test/._test_env_vars.venv"), (
    f"Expected VIRTUAL_ENV ending with '/py/tests/py-test/._test_env_vars.venv', got '{_venv}'"
)
