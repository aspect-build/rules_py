"""How a launcher starts the interpreter of a Windows venv.

`python -m venv` puts a redirector at `Scripts/python.exe`: it starts the base
interpreter and names itself in `__PYVENV_LAUNCHER__`, from which CPython finds
the venv. rules_py does the same with hermetic_launcher, so a venv works whether
Bazel delivers its files as symlinks or as regular files.
"""

load("@hermetic_launcher//launcher:lib.bzl", "launcher")

def compile_windows_venv_launcher(ctx, venv_python, output_file, embedded_args = None, transformed_args = None):
    """Declare a launcher that starts `venv_python` inside its venv.

    `sys.executable` is such a launcher, and programs start it with any
    environment, including another binary's. So it finds its runfiles from its
    own path, and uses inherited runfiles only if their manifest lists it.
    Without a runfiles tree nothing else names its runfiles, so there a program
    can't start `sys.executable` with a cleared environment.

    Args:
      ctx: the rule context. The rule needs hermetic_launcher's finalizer and
        template toolchains.
      venv_python: `VirtualenvInfo.windows_python` of the venv.
      output_file: File - the launcher to create.
      embedded_args: arguments that start with the interpreter, or None for the
        venv's `python.exe`, which is the interpreter alone.
      transformed_args: indices of the runfiles paths in `embedded_args`.
    """
    export_runfiles_env = "auto"
    if embedded_args == None:
        embedded_args, transformed_args = launcher.args_from_entrypoint(venv_python.interpreter)

        # An interpreter passes its environment on unchanged. The caller may
        # have set these variables for the program that it runs.
        export_runfiles_env = "never"
    launcher.compile_stub(
        ctx = ctx,
        embedded_args = embedded_args,
        transformed_args = transformed_args,
        embedded_env = {"__PYVENV_LAUNCHER__": launcher.to_rlocation_path(venv_python.python_exe)},
        transformed_env = ["__PYVENV_LAUNCHER__"],
        export_runfiles_env = export_runfiles_env,
        runfiles_discovery = "own",
        output_file = output_file,
    )
