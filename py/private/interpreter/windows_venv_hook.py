"""Enters the rules_py venv whose python.exe is named in RULES_PY_VENV_PYTHON."""

import os
import site
import sys

_python = os.environ.pop("RULES_PY_VENV_PYTHON", None)
if _python:
    _base_site_packages = os.path.normcase(os.path.dirname(os.path.abspath(__file__)))
    # sys._base_executable stays the real interpreter, as in a regular venv.
    sys.executable = _python
    # Reads pyvenv.cfg, then sets sys.prefix and adds the venv's site-packages.
    site.venv(None)
    if sys.base_prefix not in site.PREFIXES:
        sys.path[:] = [p for p in sys.path if os.path.normcase(p) != _base_site_packages]
