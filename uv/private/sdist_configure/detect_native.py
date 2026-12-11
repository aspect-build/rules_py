#!/usr/bin/env python3

"""Default sdist configure tool for rules_py.

Inspects a source distribution archive and reports:
- Whether it contains native/compiled source files
- Build dependencies declared in pyproject.toml / setup.cfg
- Additional deps that should be resolved from the lockfile

See //uv/private/sdist_configure:defs.bzl for the full interface contract.

Requires Python >= 3.11 (tomllib) to parse pyproject.toml; on older
interpreters [build-system] metadata is skipped with a warning.
"""

from __future__ import annotations

import configparser
import email.parser
import importlib
import os
import importlib.abc
import importlib.machinery
import json
import posixpath
import re
import sys
import tarfile
import tempfile
import types
import zipfile
from typing import NoReturn, TypedDict
from collections.abc import Callable, Iterator, Sequence

try:
    tomllib: types.ModuleType | None = importlib.import_module("tomllib")
except ModuleNotFoundError:
    tomllib = None
from pathlib import PurePosixPath

# Extensions that indicate native/compiled source code.
# Headers (.h, .hpp, .hxx) are excluded — many packages ship headers without
# any actual compilable source (e.g. pyobjc framework stubs).
NATIVE_EXTENSIONS = frozenset({
    # C
    ".c",
    # C++
    ".cc", ".cpp", ".cxx",
    # Cython
    ".pyx", ".pxd",
    # Rust
    ".rs",
    # Assembly
    ".s", ".asm",
})

# Map from file extensions to build-time package dependencies.
# Note: C/C++ extensions are handled natively by setuptools and don't need
# extra deps.
EXTENSION_TO_BUILD_DEP = {
    ".pyx": "cython",
    ".pxd": "cython",
    ".rs": "setuptools-rust",
}

_REQ_NAME_RE = re.compile(r"^([A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?)")


class ConfigureContext(TypedDict, total=False):
    src: str
    cargo_lock: str
    version: str
    deps: list[str]
    available_deps: dict[str, str]


class _OptionalDetectionResult(TypedDict, total=False):
    backend_path: list[str]
    cargo_crates: list[dict[str, str]]
    cargo_manifest: str
    cargo_workspace_root: str
    cargo_workspace_root_rel: str


class DetectionResult(_OptionalDetectionResult):
    is_native: bool
    native_files: list[str]
    build_requires: list[str]
    inferred_build_requires: list[str]
    extra_deps: list[str]
    build_backend: str | None
    has_pyproject: bool
    has_setup_py: bool
    has_setup_cfg: bool
    setup_py_setup_requires: list[str]
    setup_py_install_requires: list[str]
    console_scripts: list[str]
    reproducible: bool


def _normalize_name(name: str) -> str:
    """Normalize a Python package name (PEP 503)."""
    return re.sub(r"[-_.]+", "_", name).lower()


def _extract_name(requirement_str: str) -> str | None:
    """Extract the normalized package name from a PEP 508 requirement string."""
    m = _REQ_NAME_RE.match(requirement_str.strip())
    if m:
        return _normalize_name(m.group(1))
    return None


# --- Archive helpers ---

def _read_tar_member(tf: tarfile.TarFile, member_name: str) -> str | None:
    try:
        f = tf.extractfile(tf.getmember(member_name))
        return f.read().decode("utf-8", errors="replace") if f else None
    except (KeyError, tarfile.TarError):
        return None


def _read_zip_member(zf: zipfile.ZipFile, member_name: str) -> str | None:
    try:
        return zf.read(member_name).decode("utf-8", errors="replace")
    except KeyError:
        return None


def _open_archive(
    path: str,
) -> tuple[list[str], Callable[[str], str | None], Callable[[], None]]:
    """Open an archive. Returns (members, reader_fn, closer)."""
    if zipfile.is_zipfile(path):
        zf = zipfile.ZipFile(path, "r")
        members = [i.filename for i in zf.infolist() if not i.is_dir()]
        return members, lambda name: _read_zip_member(zf, name), zf.close

    tf = tarfile.open(path, "r:*")
    members = [m.name for m in tf.getmembers() if m.isfile()]
    return members, lambda name: _read_tar_member(tf, name), tf.close


# --- Config file parsers ---

def _parse_pyproject_build_system(
    content: str,
) -> tuple[list[str], str | None, list[str] | None]:
    """Extract [build-system] metadata from pyproject.toml content.

    Returns (requires, build_backend, backend_path) where:
    - requires: list of normalized package names
    - build_backend: the build-backend string (e.g. "setuptools.build_meta"), or None
    - backend_path: the backend-path list, or None
    """
    if tomllib is None:
        print(
            "WARNING: pyproject.toml present but tomllib is unavailable "
            "(Python < 3.11); [build-system] build requires will be missed. "
            "Run the sdist configure tool with Python >= 3.11.",
            file=sys.stderr,
        )
        return [], None, None
    data = tomllib.loads(content)
    build_system = data.get("build-system", {})
    requires = [
        name
        for requirement in build_system.get("requires", [])
        if (name := _extract_name(requirement))
    ]
    build_backend = build_system.get("build-backend")
    backend_path = build_system.get("backend-path")
    return requires, build_backend, backend_path


def _parse_setup_cfg_build_requires(content: str) -> list[str]:
    """Extract [options] setup_requires from setup.cfg content."""
    parser = configparser.ConfigParser()
    parser.read_string(content)
    raw = parser.get("options", "setup_requires", fallback="")
    if not raw:
        return []
    return [
        name
        for line in raw.strip().splitlines()
        if (name := _extract_name(line.strip()))
    ]


# --- setup.py dynamic evaluator ---
#
# setup.py is fundamentally dynamic and unsound — it's arbitrary Python.
# Rather than trying to statically analyze an ever-shrinking subset of
# patterns, we exec() the file with a capturing setup() function injected
# into the module globals. This runs in Bazel's sandbox with a hermetic
# interpreter, so the blast radius is already contained.


class _SetupCapture(BaseException):
    """Raised by our fake setup() to abort execution after capturing kwargs.

    Inherits from BaseException (not Exception) so that setup.py files
    with ``except Exception:`` blocks don't accidentally swallow it.
    """


class _MockModule(types.ModuleType):
    """A module that returns mock objects for any attribute access.

    Prevents ImportError for packages that aren't installed in the
    analysis environment (which is most of them).
    """

    def __init__(self, name: str) -> None:
        super().__init__(name)
        self.__path__ = []
        self.__file__ = f"<mock:{name}>"

    def __getattr__(self, name: str) -> object:
        if name in ("__path__", "__file__", "__name__", "__loader__", "__spec__"):
            return super().__getattribute__(name)
        # Return a new mock module for sub-attribute access
        child = _MockModule(f"{self.__name__}.{name}")
        setattr(self, name, child)
        return child

    def __call__(self, *args: object, **kwargs: object) -> _MockModule:
        return _MockModule(f"{self.__name__}()")

    def __iter__(self) -> Iterator[object]:
        return iter([])

    def __bool__(self) -> bool:
        return False

    def __str__(self) -> str:
        return ""

    def __repr__(self) -> str:
        return f"<mock:{self.__name__}>"


class _MockImportLoader(importlib.abc.Loader):
    """Loader that creates mock modules."""

    def create_module(self, spec: importlib.machinery.ModuleSpec) -> _MockModule:
        return _MockModule(spec.name)

    def exec_module(self, module: types.ModuleType) -> None:
        pass  # MockModule handles everything via __getattr__


class _MockImportFinder(importlib.abc.MetaPathFinder):
    """Import hook that returns mock modules for anything not in stdlib.

    Installed at the front of sys.meta_path during setup.py execution so
    that `from mypackage import __version__` and similar don't blow up.
    """

    _loader = _MockImportLoader()

    # Modules we allow to import normally (stdlib + stuff we need).
    _PASSTHROUGH = frozenset({
        "os", "os.path", "sys", "re", "io", "codecs", "pathlib",
        "platform", "struct", "collections", "functools", "itertools",
        "contextlib", "warnings", "errno", "stat", "posixpath",
        "ntpath", "genericpath", "fnmatch", "glob", "operator",
        "string", "textwrap", "copy", "types", "abc",
        "configparser", "json",
    })

    def find_spec(
        self,
        fullname: str,
        path: Sequence[str] | None,
        target: types.ModuleType | None = None,
    ) -> importlib.machinery.ModuleSpec | None:
        # Let stdlib and already-loaded modules through
        if fullname in self._PASSTHROUGH or fullname in sys.modules:
            return None
        # Let sub-imports of passthrough modules through
        top = fullname.split(".")[0]
        if top in self._PASSTHROUGH:
            return None
        return importlib.machinery.ModuleSpec(
            fullname, self._loader, is_package=True,
        )


def _parse_setup_py_requires(content: str) -> tuple[list[str], list[str]]:
    """Extract setup_requires and install_requires from setup.py via exec.

    Executes the setup.py with a fake setup() that captures its keyword
    arguments, and a mock import system that prevents ImportErrors.

    Args:
        content: The setup.py source code as a string.

    Returns:
        (setup_requires, install_requires) where each is a list of
        normalized package names. Returns empty lists on failure.
    """
    captured: dict[str, object] = {}

    def _fake_setup(*args: object, **kwargs: object) -> NoReturn:
        captured.update(kwargs)
        raise _SetupCapture()

    # Build fake setuptools/distutils modules with our capturing setup()
    fake_setuptools = _MockModule("setuptools")
    setattr(fake_setuptools, "setup", _fake_setup)
    setattr(fake_setuptools, "find_packages", lambda *a, **kw: [])
    setattr(fake_setuptools, "find_namespace_packages", lambda *a, **kw: [])
    setattr(fake_setuptools, "Extension", lambda *a, **kw: None)

    fake_distutils = _MockModule("distutils")
    fake_distutils_core = _MockModule("distutils.core")
    setattr(fake_distutils_core, "setup", _fake_setup)
    setattr(fake_distutils, "core", fake_distutils_core)

    # Snapshot state we're about to mutate
    old_meta_path = sys.meta_path[:]
    old_modules = sys.modules.copy()
    old_argv = sys.argv[:]
    old_path = sys.path[:]
    old_cwd = os.getcwd()

    finder = _MockImportFinder()
    failed = False

    # Redirect stdout/stderr to temp files so stray print() calls from
    # setup.py don't corrupt our JSON output.  We only replay the captured
    # output if the exec fails.
    stdout_tmp = tempfile.TemporaryFile(mode="w+")
    stderr_tmp = tempfile.TemporaryFile(mode="w+")
    old_stdout = sys.stdout
    old_stderr = sys.stderr

    try:
        # Install our mocks
        sys.meta_path.insert(0, finder)
        sys.modules["setuptools"] = fake_setuptools
        sys.modules["distutils"] = fake_distutils
        sys.modules["distutils.core"] = fake_distutils_core
        sys.argv = ["setup.py"]
        sys.stdout = stdout_tmp
        sys.stderr = stderr_tmp

        # Build module globals with setup() available at top level
        globs = {
            "__name__": "__main__",
            "__file__": "setup.py",
            "__builtins__": __builtins__,
            "setup": _fake_setup,
        }

        exec(compile(content, "setup.py", "exec"), globs)
    except _SetupCapture:
        pass  # Expected — setup() was called and we captured kwargs
    except BaseException:
        # setup.py did something we can't handle (runtime errors,
        # SystemExit from sys.exit(), KeyboardInterrupt, etc.)
        failed = True
    finally:
        # Restore state
        sys.stdout = old_stdout
        sys.stderr = old_stderr
        sys.argv = old_argv
        sys.path[:] = old_path
        sys.meta_path[:] = old_meta_path
        try:
            os.chdir(old_cwd)
        except OSError:
            pass
        # Remove any modules our mock finder injected
        for name in list(sys.modules):
            if name not in old_modules:
                del sys.modules[name]
        sys.modules.update(old_modules)

        # On failure, dump captured output so the user can debug.
        if failed:
            for tmp, dest in ((stdout_tmp, old_stderr), (stderr_tmp, old_stderr)):
                tmp.seek(0)
                data = tmp.read()
                if data:
                    dest.write(data)
        stdout_tmp.close()
        stderr_tmp.close()

    if failed:
        return [], []

    def _extract_names(key: str) -> list[str]:
        value = captured.get(key)
        if not isinstance(value, (list, tuple)):
            return []
        return [
            name
            for item in value
            if isinstance(item, str) and (name := _extract_name(item))
        ]

    setup_requires = _extract_names("setup_requires")
    install_requires = _extract_names("install_requires")
    return setup_requires, install_requires


# --- Detection ---

def _parse_cargo_lock(content: str) -> list[dict[str, str]]:
    """The dependency crates a Cargo.lock pins: name, version, source, checksum.

    Packages without a `source` are the workspace's own crates (the root
    package, path dependencies) and are already in the sdist; everything else
    is what cargo would otherwise fetch at build time.

    Raises:
        ValueError: when the lock cannot be parsed — an empty file, malformed
            TOML, or no tomllib. Callers must reject it: an unparsed lock
            would otherwise silently degrade the build into resolving crates
            online, whatever this lock actually pinned.
    """
    if not content:
        raise ValueError("the file is empty")
    if tomllib is None:
        raise ValueError("parsing a Cargo.lock requires Python >= 3.11 (tomllib)")
    try:
        data = tomllib.loads(content)
    except tomllib.TOMLDecodeError as e:
        raise ValueError(f"invalid TOML: {e}") from e
    crates = []
    for pkg in data.get("package", []):
        source = pkg.get("source")
        if not source:
            continue
        crates.append({
            "name": str(pkg.get("name", "")),
            "version": str(pkg.get("version", "")),
            "source": str(source),
            "checksum": str(pkg.get("checksum", "")),
        })
    return crates


def _parse_maturin_manifest_path(pyproject_content: str) -> str | None:
    """The [tool.maturin] manifest-path value, or None when unset."""
    if tomllib is None:
        return None
    try:
        data = tomllib.loads(pyproject_content)
    except tomllib.TOMLDecodeError:
        return None
    tool = data.get("tool", {})
    maturin = tool.get("maturin", {}) if isinstance(tool, dict) else {}
    value = maturin.get("manifest-path") if isinstance(maturin, dict) else None
    return value if isinstance(value, str) and value else None


def _parse_setuptools_rust_manifests(pyproject_content: str) -> list[str]:
    """Manifest paths declared under [tool.setuptools-rust] ext-modules/bins."""
    if tomllib is None:
        return []
    try:
        data = tomllib.loads(pyproject_content)
    except tomllib.TOMLDecodeError:
        return []
    tool = data.get("tool", {})
    st_rust = tool.get("setuptools-rust", {}) if isinstance(tool, dict) else {}
    if not isinstance(st_rust, dict):
        return []
    paths: list[str] = []
    for section in ("ext-modules", "bins"):
        entries = st_rust.get(section)
        if not isinstance(entries, list):
            continue
        for entry in entries:
            if not isinstance(entry, dict):
                continue
            rel = entry.get("path", "Cargo.toml")
            if isinstance(rel, str) and rel:
                paths.append(rel)
    return paths


def _manifest_has_workspace(content: str | None) -> bool:
    """Whether a Cargo.toml declares a [workspace] table."""
    if not content or tomllib is None:
        return False
    try:
        data = tomllib.loads(content)
    except tomllib.TOMLDecodeError:
        return False
    return isinstance(data.get("workspace"), dict)


def _workspace_root_for_manifest(
    manifest: str,
    manifest_set: set[str],
    workspace_cache: dict[str, bool],
    read_fn: Callable[[str], str | None],
) -> str:
    """The [workspace] root Cargo.toml governing `manifest`, or `manifest` itself."""
    def _is_workspace(path_str: str) -> bool:
        if path_str not in workspace_cache:
            workspace_cache[path_str] = _manifest_has_workspace(read_fn(path_str))
        return workspace_cache[path_str]

    if _is_workspace(manifest):
        return manifest
    parent = PurePosixPath(manifest).parent
    for ancestor in parent.parents:
        candidate = str(ancestor / "Cargo.toml") if str(ancestor) != "." else "Cargo.toml"
        if candidate in manifest_set and _is_workspace(candidate):
            return candidate
    return manifest


def _shared_workspace_root(
    target_manifests: Sequence[str],
    all_manifests: Sequence[str],
    read_fn: Callable[[str], str | None],
) -> str | None:
    """The common [workspace] root manifest if every target manifest belongs to it, else None."""
    manifest_set = set(all_manifests)
    workspace_cache: dict[str, bool] = {}
    roots = {
        _workspace_root_for_manifest(manifest, manifest_set, workspace_cache, read_fn)
        for manifest in target_manifests
    }
    return next(iter(roots)) if len(roots) == 1 else None


def _resolve_cargo_layout(
    members: Sequence[str],
    build_backend: str | None,
    declared: Sequence[str],
    pyproject_path: str | None,
    pyproject_content: str | None,
    read_fn: Callable[[str], str | None],
) -> tuple[str | None, str | None]:
    """Return `(manifest, workspace_root_manifest)` for a Rust sdist, or `(None, None)`.

    maturin honors `[tool.maturin] manifest-path`, else keeps the manifest
    next to pyproject.toml. setuptools-rust honors declarative
    `[[tool.setuptools-rust.ext-modules]]` and `[[tool.setuptools-rust.bins]]`
    manifest paths in pyproject.toml; when omitted, a single manifest or a
    single Cargo workspace covering all shipped manifests resolves cleanly,
    while multiple independent workspaces fail explicitly.

    Raises:
        ValueError: when a Rust build's manifest or workspace cannot be determined.
    """
    if build_backend == "maturin":
        is_rust = True
    else:
        is_rust = "setuptools_rust" in declared
    if not is_rust:
        return None, None

    manifests = sorted(
        (m for m in members if PurePosixPath(m).name == "Cargo.toml"),
        key=lambda m: (len(PurePosixPath(m).parts), m),
    )
    manifest_set = set(manifests)
    workspace_cache: dict[str, bool] = {}

    def _with_workspace(manifest: str) -> tuple[str, str]:
        return manifest, _workspace_root_for_manifest(manifest, manifest_set, workspace_cache, read_fn)

    base = PurePosixPath(pyproject_path).parent if pyproject_path else PurePosixPath(".")
    if build_backend == "maturin":
        selected = None
        if pyproject_content:
            rel = _parse_maturin_manifest_path(pyproject_content)
            if rel:
                selected = posixpath.normpath(str(PurePosixPath(base, rel)))
                if selected not in members:
                    raise ValueError(
                        f"maturin's [tool.maturin] manifest-path '{rel}' does not exist in the sdist"
                    )
                return _with_workspace(selected)
        selected = str(base / "Cargo.toml")
        if selected in members:
            return _with_workspace(selected)
        raise ValueError("the maturin sdist has no Cargo.toml next to pyproject.toml; nothing to lock or build")

    if pyproject_content:
        declared_rels = _parse_setuptools_rust_manifests(pyproject_content)
        if declared_rels:
            selected_list: list[str] = []
            for rel in declared_rels:
                resolved = posixpath.normpath(str(PurePosixPath(base, rel)))
                if resolved not in members:
                    raise ValueError(
                        f"setuptools-rust's [tool.setuptools-rust] manifest path '{rel}' does not exist in the sdist"
                    )
                if resolved not in selected_list:
                    selected_list.append(resolved)
            if len(selected_list) == 1:
                return _with_workspace(selected_list[0])
            root = _shared_workspace_root(selected_list, manifests, read_fn)
            if root:
                return root, root
            raise ValueError(
                "setuptools-rust declares manifests across independent Cargo workspaces ({}); "
                "a single cargo_lock cannot represent this layout".format(", ".join(selected_list))
            )

    if len(manifests) == 1:
        return _with_workspace(manifests[0])
    if not manifests:
        raise ValueError("the sdist declares setuptools-rust but ships no Cargo.toml")
    root = _shared_workspace_root(manifests, manifests, read_fn)
    if root:
        return root, root
    raise ValueError(
        "the sdist ships {} Cargo.toml files across independent Cargo workspaces ({}) and the one "
        "setuptools-rust builds is named in setup.py, which rules_py cannot parse; vendoring or "
        "injecting a Cargo.lock for this layout is not supported".format(len(manifests), ", ".join(manifests))
    )


def _find_cargo_lock(members: Sequence[str], workspace_root_manifest: str | None) -> str | None:
    """The sdist's Cargo.lock: always the workspace root's lock for Rust builds.

    Cargo resolves dependencies against the Cargo.lock at the workspace root,
    ignoring any stale lock sitting beside a workspace member. When
    `workspace_root_manifest` is known, only that workspace root's Cargo.lock
    is accepted. Non-Rust sdists keep the lenient shallowest fallback (they
    never drive vendoring).
    """
    locks = [m for m in members if PurePosixPath(m).name == "Cargo.lock"]
    if not locks:
        return None
    if workspace_root_manifest:
        parent = PurePosixPath(workspace_root_manifest).parent
        expected = "Cargo.lock" if str(parent) == "." else str(parent / "Cargo.lock")
        return expected if expected in locks else None
    shallowest = min(len(PurePosixPath(m).parts) for m in locks)
    shallow = sorted(m for m in locks if len(PurePosixPath(m).parts) == shallowest)
    return shallow[0]


def _find_config_file(members: Sequence[str], filename: str) -> str | None:
    """Find a config file, accounting for the typical top-level sdist directory."""
    if filename in members:
        return filename
    for m in members:
        parts = PurePosixPath(m).parts
        if len(parts) == 2 and parts[1] == filename:
            return m
    return None


def _parse_console_scripts(content: str) -> list[str]:
    """Return normalized console scripts from an egg-info entry_points.txt."""
    scripts: dict[str, str] = {}
    in_console_scripts = False
    for raw_line in content.splitlines():
        line = raw_line.split(";", 1)[0].split("#", 1)[0].strip()
        if not line:
            continue
        if line.startswith("[") and line.endswith("]"):
            in_console_scripts = line[1:-1].strip() == "console_scripts"
            continue
        if not in_console_scripts:
            continue

        name, separator, target = line.partition("=")
        name = name.strip()
        module, colon, function = target.partition(":")
        module = module.strip()
        function, extra, extras = function.partition("[")
        function = function.strip()
        if (
            not separator
            or not colon
            or name in ("", ".", "..")
            or any(char in name for char in ("/", "\\", "=", " ", "\t", "\n", "\r"))
            or not module
            or not function
            or (extra and (not extras.endswith("]") or "[" in extras or "]" in extras[:-1]))
            or any(char in module or char in function for char in ("=", ":", "[", "]", " ", "\t", "\n", "\r"))
        ):
            continue
        scripts[name] = f"{name}={module}:{function}"
    return sorted(scripts.values())


def detect(archive_path: str, context: ConfigureContext) -> DetectionResult:
    """Run detection on an sdist archive.

    Args:
        archive_path: Path to the archive file.
        context: Build context dict (from context JSON), or empty dict.

    Returns:
        Result dict conforming to the sdist configure output schema.
    """
    members, read_fn, close_fn = _open_archive(archive_path)
    try:
        # Detect native source files
        native_files = []
        seen_extensions = set()
        for name in members:
            suffix = PurePosixPath(name).suffix.lower()
            if suffix in NATIVE_EXTENSIONS:
                native_files.append(name)
                seen_extensions.add(suffix)

        # Infer build deps from file extensions
        inferred = set()
        for ext in seen_extensions:
            dep = EXTENSION_TO_BUILD_DEP.get(ext)
            if dep:
                inferred.add(_normalize_name(dep))

        # Parse declared build deps and build-system metadata
        declared = []
        build_backend = None
        backend_path = None
        pyproject_content = None

        pyproject_path = _find_config_file(members, "pyproject.toml")
        if pyproject_path:
            content = read_fn(pyproject_path)
            if content:
                pyproject_content = content
                requires, build_backend, backend_path = _parse_pyproject_build_system(content)
                declared.extend(requires)

        setup_cfg_path = _find_config_file(members, "setup.cfg")
        if setup_cfg_path:
            content = read_fn(setup_cfg_path)
            if content:
                declared.extend(_parse_setup_cfg_build_requires(content))

        # Match the root distribution name rather than path depth: setuptools
        # src-layout projects place their own egg-info below src/ or another
        # package directory, while differently named metadata may be vendored.
        member_paths = [(name, PurePosixPath(name)) for name in members]
        rooted = len({path.parts[0] for _, path in member_paths}) == 1
        pkg_info_paths = [
            name for name, path in member_paths
            if len(path.parts) == (2 if rooted else 1)
            and path.name == "PKG-INFO"
        ]
        package_name = None
        if len(pkg_info_paths) == 1:
            content = read_fn(pkg_info_paths[0])
            if content:
                package_name = email.parser.Parser().parsestr(content, headersonly=True).get("Name")
                if package_name:
                    package_name = _normalize_name(package_name)
        egg_info = [
            (name, path) for name, path in member_paths
            if len(path.parts) >= 2
            and path.parts[-2].endswith(".egg-info")
            and path.name == "entry_points.txt"
        ]
        if package_name:
            entry_points_paths = [
                name for name, path in egg_info
                if _normalize_name(path.parts[-2][:-len(".egg-info")]) == package_name
            ]
        else:
            # Git archives may not carry root PKG-INFO. Preserve the direct
            # egg-info fallback without admitting nested vendored metadata.
            depth = 3 if rooted else 2
            entry_points_paths = [
                name for name, path in egg_info
                if len(path.parts) == depth
            ]
        console_scripts = []
        if len(entry_points_paths) == 1:
            content = read_fn(entry_points_paths[0])
            if content:
                console_scripts = _parse_console_scripts(content)

        # Parse setup.py for setup_requires / install_requires
        setup_py_path = _find_config_file(members, "setup.py")
        has_setup_py = setup_py_path is not None
        executed_setup_py = False
        setup_py_setup_requires: list[str] = []
        setup_py_install_requires: list[str] = []
        if setup_py_path:
            setup_py_content = read_fn(setup_py_path)
            if setup_py_content:
                executed_setup_py = True
                setup_py_setup_requires, setup_py_install_requires = (
                    _parse_setup_py_requires(setup_py_content)
                )
                declared.extend(setup_py_setup_requires)

        # Last: the Rust layout. `declared` is complete by now, which the
        # manifest resolution depends on (setuptools-rust may be declared in
        # setup.py's setup_requires).
        cargo_manifest, cargo_workspace_manifest = _resolve_cargo_layout(
            members,
            build_backend,
            declared,
            pyproject_path,
            pyproject_content,
            read_fn,
        )
        cargo_workspace_root: str | None = None
        cargo_workspace_root_rel: str | None = None
        if cargo_workspace_manifest is not None:
            ws_parent = PurePosixPath(cargo_workspace_manifest).parent
            cargo_workspace_root = str(ws_parent)
            if rooted:
                rel_parts = ws_parent.parts[1:]
                cargo_workspace_root_rel = "/".join(rel_parts) if rel_parts else "."
            else:
                cargo_workspace_root_rel = str(ws_parent)
        cargo_crates = None
        context_lock = context.get("cargo_lock")
        if context_lock:
            try:
                with open(context_lock, encoding="utf-8") as f:
                    content = f.read()
                cargo_crates = _parse_cargo_lock(content)
            except (OSError, ValueError) as e:
                raise ValueError(
                    f"the Cargo.lock declared via uv.override_package(cargo_lock = ...) ({context_lock}) is unusable: {e}. "
                    "Regenerate it with `bazel run <the sdist_build repository>//:cargo_lock` or drop the override."
                ) from e
        else:
            cargo_lock_path = _find_cargo_lock(members, cargo_workspace_manifest)
            if cargo_lock_path:
                content = read_fn(cargo_lock_path) or ""
                try:
                    cargo_crates = _parse_cargo_lock(content)
                except ValueError as e:
                    raise ValueError(
                        f"{cargo_lock_path}, shipped in the sdist, is unusable: {e}. The build would resolve crates online; "
                        "fix or drop it, or replace it with uv.override_package(cargo_lock = ...)."
                    ) from e
    finally:
        close_fn()

    # Legacy setup.py-only packages (no pyproject.toml) implicitly need
    # setuptools and wheel to build.
    if not pyproject_path and has_setup_py:
        if "setuptools" not in {_normalize_name(d) for d in declared}:
            declared.append("setuptools")
        if "wheel" not in {_normalize_name(d) for d in declared}:
            declared.append("wheel")

    # Deduplicate declared
    seen = set()
    declared_dedup = []
    for name in declared:
        if name not in seen:
            seen.add(name)
            declared_dedup.append(name)

    # Compute extra_deps: names from declared + inferred that are resolvable
    # from available_deps but not already in the explicit deps list.
    available_deps = context.get("available_deps", {})
    provided_labels = set(context.get("deps", []))

    all_discovered = set(declared_dedup) | inferred
    extra_deps = sorted(
        name for name in all_discovered
        if name in available_deps
        and available_deps[name] not in provided_labels
    )

    # Reproducible only when inspection relied solely on static metadata from
    # the archive: executing setup.py can observe host state (or fail and fall
    # back to empty lists), and skipping pyproject.toml on Python < 3.11
    # depends on the host interpreter version.
    reproducible = not executed_setup_py and not (
        pyproject_path is not None and tomllib is None
    )

    result: DetectionResult = {
        "is_native": bool(native_files),
        "native_files": native_files,
        "build_requires": declared_dedup,
        "inferred_build_requires": sorted(inferred),
        "extra_deps": extra_deps,
        "build_backend": build_backend,
        "has_pyproject": pyproject_path is not None,
        "has_setup_py": has_setup_py,
        "has_setup_cfg": setup_cfg_path is not None,
        "setup_py_setup_requires": setup_py_setup_requires,
        "setup_py_install_requires": setup_py_install_requires,
        "console_scripts": console_scripts,
        "reproducible": reproducible,
    }
    if backend_path is not None:
        result["backend_path"] = backend_path
    if cargo_manifest is not None:
        result["cargo_manifest"] = cargo_manifest
    if cargo_workspace_root is not None:
        result["cargo_workspace_root"] = cargo_workspace_root
    if cargo_workspace_root_rel is not None:
        result["cargo_workspace_root_rel"] = cargo_workspace_root_rel
    if cargo_crates is not None:
        result["cargo_crates"] = cargo_crates
    return result


def main() -> None:
    if len(sys.argv) not in (2, 3):
        print(
            "Usage: detect_native.py <archive-path> [<context-json-path>]",
            file=sys.stderr,
        )
        sys.exit(1)

    archive_path = sys.argv[1]
    context: ConfigureContext = {}
    if len(sys.argv) == 3:
        with open(sys.argv[2]) as f:
            context = json.load(f)

    try:
        result = detect(archive_path, context)
    except ValueError as e:
        print(f"Error inspecting {archive_path}: {e}", file=sys.stderr)
        sys.exit(2)
    except Exception as e:
        print(f"Error inspecting {archive_path}: {e}", file=sys.stderr)
        sys.exit(1)

    json.dump(result, sys.stdout)


if __name__ == "__main__":
    main()
