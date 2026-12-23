"""Toolchain-derived path and flag resolution for venv assembly."""

load("@bazel_lib//lib:paths.bzl", "to_rlocation_path")

def _relative_up(depth):
    """Join ``depth`` repetitions of ``..`` into a single relative path."""
    return "/".join([".."] * depth)

def _package_depth(ctx):
    """Count the ``/``-separated segments in the target's Bazel package."""
    return len(ctx.label.package.split("/")) if ctx.label.package else 0

def _py_versions(py_toolchain):
    """Compute the ``lib/`` directory names used by wheels and the venv.

    Wheels always use ``python<MAJ>.<MIN>`` regardless of freethreaded
    status — the unpacker hardcodes this layout. Freethreaded CPython
    3.13+ expects site-packages under ``python<MAJ>.<MIN>t/``, so the
    venv directory name carries the ``t`` suffix when applicable.

    Returns:
      ``(wheel_py_ver, venv_py_ver)``
    """
    base = "python{}.{}".format(
        py_toolchain.interpreter_version_info.major,
        py_toolchain.interpreter_version_info.minor,
    )
    return base, base + ("t" if py_toolchain.freethreaded else "")

def _site_packages_dir(venv_py_ver, is_windows):
    """The venv-relative site-packages directory that CPython's ``site`` reads.

    ``Lib/site-packages`` on Windows and ``lib/pythonX.Y/site-packages``
    elsewhere.
    """
    if is_windows:
        return "Lib/site-packages"
    return "lib/{}/site-packages".format(venv_py_ver)

def _site_packages_escape(package_depth, site_packages_dir):
    """Relative path from ``<venv>/<site_packages_dir>/`` to the runfiles root.

    Ascends: workspace (1) + package segments (N) + venv dir (1) +
    ``site_packages_dir`` segments.
    """
    return _relative_up(2 + package_depth + len(site_packages_dir.split("/")))

def _venv_root_escape(package_depth):
    """Relative path from the venv root (``sys.prefix``) to the runfiles
    root.

    Ascends: workspace (1) + package segments (N) + venv dir (1) = 2 + N.
    """
    return _relative_up(2 + package_depth)

def _check_windows_python(py_toolchain):
    """Fail for a Python that can't start from a relocatable venv on Windows.

    With the empty ``home`` that Windows needs (see ``_uses_empty_venv_home``),
    CPython 3.10 and older find their standard library only if the venv's
    ``python.exe`` is a symlink to the interpreter, which Windows can't rely on.
    """
    version = py_toolchain.interpreter_version_info
    if (version.major, version.minor) < (3, 11):
        fail("rules_py venvs on Windows need Python 3.11 or newer, but this target uses Python {}.{}.".format(
            version.major,
            version.minor,
        ))

def _uses_empty_venv_home(py_toolchain, is_windows):
    """Whether to leave ``home`` empty in ``pyvenv.cfg``.

    Always on Windows: CPython resolves a relative ``home`` against the
    startup cwd rather than the venv, while an empty ``home`` makes it
    search for the stdlib from the real path of the venv's ``bin/python``
    symlink:
    https://github.com/python/cpython/blob/v3.14.3/Modules/getpath.py#L448-L449

    CPython 3.11+ runfiles interpreters with build-time venv support
    elsewhere resolve a relocatable ``bin/python`` symlink correctly
    only when ``home`` is empty and ``relocatable = true``. With a
    non-empty relative ``home``, ``getpath.py`` resolves from the startup
    cwd, which breaks under sandbox/RBE where the cwd is not the
    execroot. python-build-standalone releases since 20251205 (3.14) and
    20251217 (3.11-3.13) patch ``getpath`` to locate the stdlib from the
    real path of libpython first, which hides this; earlier releases fail
    to import ``encodings``.

    Omitting the key entirely leaves ``sys._base_executable`` at the
    outer venv symlink, so a stdlib-created nested venv writes the outer
    venv's ``bin/`` as ``home`` — also incorrect.

    See ``getpath.py`` L362-365, L431-432 and ``Lib/venv/__init__.py``
    L158-166:
    https://github.com/python/cpython/blob/3bb231a6/Modules/getpath.py#L362-L365
    """
    if is_windows:
        return True
    return (
        getattr(py_toolchain.toolchain, "implementation_name", None) == "cpython" and
        getattr(py_toolchain.toolchain, "supports_build_time_venv", False) and
        py_toolchain.interpreter_version_info.major == 3 and
        py_toolchain.interpreter_version_info.minor >= 11
    )

def _pyvenv_home(ctx, py_toolchain, is_windows, venv_root_escape):
    """Resolve the ``home =`` line for ``pyvenv.cfg``.

    Two branches:

    - Empty on Windows and for qualifying CPython 3.11+ (see
      ``_uses_empty_venv_home``).
    - A venv-root-relative path to the interpreter's ``bin/`` otherwise.
    """
    if _uses_empty_venv_home(py_toolchain, is_windows):
        return ""
    interpreter_rlocation = to_rlocation_path(ctx, py_toolchain.python)
    interpreter_bin_dir = "/".join(interpreter_rlocation.split("/")[:-1])
    return "{}/{}".format(venv_root_escape, interpreter_bin_dir)

def _versioned_python_names(py_toolchain):
    """Symlink names under which CPython looks itself up.

    ``python3``, ``python3.<MIN>``, and ``python3.<MIN>t`` for
    freethreaded builds. All point at the sibling ``python`` symlink.
    """
    major = py_toolchain.interpreter_version_info.major
    minor = py_toolchain.interpreter_version_info.minor
    names = ["python{}".format(major), "python{}.{}".format(major, minor)]
    if py_toolchain.freethreaded:
        names.append("python{}.{}t".format(major, minor))
    return names

def _bin_python_target_path(ctx, py_toolchain, package_depth):
    """Compute the ``target_path`` for the ``bin/python`` unresolved
    symlink.

    Uses an explicit relative path through the runfiles tree instead of
    Bazel's ``target_file`` mechanism. ``target_file`` lets Bazel choose
    the symlink target, and the choice (relative vs absolute) differs
    across Bazel versions — Bazel 8 tends relative, Bazel 9 absolute.
    Absolute targets bake in the build-host execroot path, which does
    not exist inside an OCI container, leaving ``bin/python`` as a
    dangling symlink.

    From ``<venv>/bin/``, ascends bin (1) + venv (1) + package (N) +
    workspace (1) = 3 + N, then descends into the interpreter's
    rlocation path.
    """
    return "{}/{}".format(
        _relative_up(3 + package_depth),
        to_rlocation_path(ctx, py_toolchain.python),
    )

def _interpreter_dir_dlls(py_toolchain):
    """The runtime's ``python*.dll`` and ``vcruntime*.dll`` beside its interpreter.

    The last resort for toolchains that have neither rules_py's ``venv_dlls`` nor
    rules_python 2.0's ``venv_bin_files``, such as rules_python before 2.0. It
    flattens all of the runtime's files, which ``venv_dlls`` exists to avoid.
    Matches the ``venv_dlls`` glob in the interpreter repositories rules_py
    generates, case-insensitively as ``python -m venv --symlinks`` does.
    """
    interpreter_dir = py_toolchain.python.dirname
    dlls = []
    for f in py_toolchain.files.to_list():
        if (f.dirname == interpreter_dir and
            f.extension.lower() == "dll" and
            f.basename.lower().startswith(("python", "vcruntime"))):
            dlls.append(f)
    return sorted(dlls, key = lambda f: f.basename)

def _windows_bin_links(py_toolchain):
    """Extra ``bin/`` symlinks that Windows needs to find and start the venv's interpreter.

    Windows finds only ``python.exe`` on ``PATH``, and loads a program's DLLs from
    the directory it was started from, so ``bin/`` gets both.

    Returns:
      dict of ``bin/``-relative name to the file it links to.
    """
    links = {"python.exe": py_toolchain.python}
    dlls = py_toolchain.venv_dlls

    # Toolchains not generated by rules_py don't provide `venv_dlls`.
    # rules_python 2.0+ runtimes declare the same DLLs as `venv_bin_files`
    # (`*.dll` beside the interpreter), and link all of them into their own
    # venvs. Older runtimes declare nothing, so as a last resort find the DLLs
    # among the runtime's files, which flattens the whole runtime.
    if dlls == None:
        dlls = getattr(py_toolchain.toolchain, "venv_bin_files", None)
        if not dlls:
            dlls = _interpreter_dir_dlls(py_toolchain)
    for dll in dlls:
        links[dll.basename] = dll
    return links

def resolve_venv_toolchain(ctx, *, py_toolchain, is_windows, venv_name):
    """Compute toolchain-derived paths and flags for venv assembly.

    Args:
      ctx: The rule context.
      py_toolchain: Resolved Python toolchain struct from py_semantics.
      is_windows: Whether the venv targets Windows.
      venv_name: The venv dir basename (e.g. ``.venv_stem``).

    Returns:
      struct with ``wheel_py_ver``, ``venv_py_ver``, ``escape``,
      ``venv_to_runfiles_escape``, ``site_packages_rel``,
      ``pyvenv_home``, ``versioned_python_names``,
      ``bin_python_target_path``, ``windows_bin_links``.
    """
    if is_windows:
        _check_windows_python(py_toolchain)
    wheel_py_ver, venv_py_ver = _py_versions(py_toolchain)
    depth = _package_depth(ctx)
    venv_to_runfiles_escape = _venv_root_escape(depth)
    site_packages_dir = _site_packages_dir(venv_py_ver, is_windows)

    return struct(
        wheel_py_ver = wheel_py_ver,
        venv_py_ver = venv_py_ver,
        escape = _site_packages_escape(depth, site_packages_dir),
        venv_to_runfiles_escape = venv_to_runfiles_escape,
        site_packages_rel = "{}/{}".format(venv_name, site_packages_dir),
        pyvenv_home = _pyvenv_home(ctx, py_toolchain, is_windows, venv_to_runfiles_escape),
        versioned_python_names = _versioned_python_names(py_toolchain),
        bin_python_target_path = _bin_python_target_path(ctx, py_toolchain, depth),
        windows_bin_links = _windows_bin_links(py_toolchain) if is_windows else {},
    )
