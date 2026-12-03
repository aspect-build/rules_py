"""pytest must be rooted in the runfiles tree the launcher started in."""

import os
from pathlib import Path


def test_rootdir_is_the_runfiles_root(request) -> None:
    assert Path(request.config.rootpath).resolve() == Path(os.getcwd()).resolve()
