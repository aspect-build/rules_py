"""How a launcher starts the interpreter of a Windows venv.

`python -m venv` puts a redirector at `Scripts/python.exe`: it starts the base
interpreter and names itself in `__PYVENV_LAUNCHER__`, from which CPython finds
the venv. rules_py does the same with hermetic_launcher, so a venv works whether
Bazel delivers its files as symlinks or as regular files.
"""

load("@hermetic_launcher//launcher:lib.bzl", "launcher")

# CPython 3.10 and older look for the standard library in `home` alone, which is
# relative to nothing useful in a relocatable venv. There the startup hook of
# rules_py's interpreters (//py/private/interpreter:windows_venv_hook.bzl)
# activates the venv that this variable names.
_HOOK_ENV = "RULES_PY_VENV_PYTHON"

def windows_venv_python(py_toolchain, python_exe):
    """Describe how to start the interpreter of a Windows venv.

    Args:
      py_toolchain: the resolved interpreter, from `py_semantics`.
      python_exe: File - the venv's `bin/python.exe`.

    Returns:
      struct for `compile_windows_venv_launcher`.
    """
    version = py_toolchain.interpreter_version_info
    has_getpath_py = (int(version.major), int(version.minor)) >= (3, 11)
    return struct(
        interpreter = py_toolchain.python,
        python_exe = python_exe,
        env = "__PYVENV_LAUNCHER__" if has_getpath_py else _HOOK_ENV,
    )

def compile_windows_venv_launcher(ctx, venv_python, output_file, embedded_args = None, transformed_args = None):
    """Declare a launcher that starts `venv_python` inside its venv.

    It looks in its own runfiles tree first. `sys.executable` is such a launcher,
    and programs start it with any environment, or none.

    Args:
      ctx: the rule context. The rule needs hermetic_launcher's finalizer and
        template toolchains.
      venv_python: struct from `windows_venv_python`.
      output_file: File - the launcher to create.
      embedded_args: arguments that start with the interpreter, or None for the
        interpreter alone.
      transformed_args: indices of the runfiles paths in `embedded_args`.
    """
    if embedded_args == None:
        embedded_args, transformed_args = launcher.args_from_entrypoint(venv_python.interpreter)
    launcher.compile_stub(
        ctx = ctx,
        embedded_args = embedded_args,
        transformed_args = transformed_args,
        embedded_env = {venv_python.env: launcher.to_rlocation_path(venv_python.python_exe)},
        transformed_env = [venv_python.env],
        prefer_own_runfiles = True,
        output_file = output_file,
    )
