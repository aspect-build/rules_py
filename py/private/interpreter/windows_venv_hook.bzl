"""Lets CPython 3.10 and older run in a rules_py venv on Windows.

Later versions find the standard library beside the real interpreter when
`__PYVENV_LAUNCHER__` names a venv. These need an absolute `home` in
`pyvenv.cfg` instead, which a relocatable venv can't have. So the launcher starts
them as the base interpreter, and this hook enters the venv during startup.
"""

_HOOK = Label("//py/private/interpreter:windows_venv_hook.py")
_SITE_PACKAGES = "Lib/site-packages/"
_MODULE = "_rules_py_windows_venv"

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
    rctx.file(_SITE_PACKAGES + _MODULE + ".py", rctx.read(_HOOK), executable = False)
    rctx.file(_SITE_PACKAGES + _MODULE + ".pth", "import " + _MODULE + "\n", executable = False)
