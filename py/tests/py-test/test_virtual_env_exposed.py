import os
import sys
from pathlib import Path

_expected_suffix = "/py/tests/py-test/.test_virtual_env_exposed.venv"
_actual = os.environ.get("VIRTUAL_ENV")
assert _actual is not None and os.path.isabs(_actual), f"Expected absolute VIRTUAL_ENV, got '{_actual}'"
assert _actual == sys.prefix, f"Expected VIRTUAL_ENV '{sys.prefix}', but got '{_actual}'"
assert Path(_actual).as_posix().endswith(_expected_suffix), (
    f"Expected VIRTUAL_ENV ending with '{_expected_suffix}', got '{_actual}'"
)
