"""Lets CPython 3.10 and older run in a rules_py venv on Windows.

Later versions find the standard library beside the real interpreter when
`__PYVENV_LAUNCHER__` names a venv. These need an absolute `home` in
`pyvenv.cfg` instead, which a relocatable venv can't have. So the launcher starts
them as the base interpreter, and this hook enters the venv during startup.
"""

_SITE_PACKAGES = "Lib/site-packages/"
_MODULE = "_rules_py_windows_venv"

_HOOK = """\
\"\"\"Enters the rules_py venv whose python.exe is named in RULES_PY_VENV_PYTHON.\"\"\"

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
"""

# In a venv, multiprocessing starts the base interpreter itself, and names the
# venv in __PYVENV_LAUNCHER__.
_POPEN = "Lib/multiprocessing/popen_spawn_win32.py"
_POPEN_OLD = 'env["__PYVENV_LAUNCHER__"] = sys.executable'
_POPEN_NEW = 'env["RULES_PY_VENV_PYTHON"] = sys.executable'

def install_windows_venv_hook(rctx):
    """Install the startup hook in an extracted Windows interpreter.

    Args:
      rctx: the interpreter's repository context.
    """
    popen = rctx.path(_POPEN)
    if popen.exists:
        rctx.file(_POPEN, rctx.read(popen).replace(_POPEN_OLD, _POPEN_NEW), executable = False)
    rctx.file(_SITE_PACKAGES + _MODULE + ".py", _HOOK, executable = False)
    rctx.file(_SITE_PACKAGES + _MODULE + ".pth", "import " + _MODULE + "\n", executable = False)
