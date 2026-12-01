import os
import subprocess
import sys

from foo import add


def test_add() -> None:
    assert add(1, 2) == 3


def test_absolute_in_subprocess() -> None:
    subprocess.run(
        [sys.executable, "-c", "from foo import absolute; assert absolute(-2) == 2"],
        env={**os.environ, "PYTHONPATH": os.pathsep.join(sys.path)},
        check=True,
    )
