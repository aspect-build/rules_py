"""Providers to share information between targets in the graph."""

load("//py/private:wheel_layout.bzl", "derive_layout")

_PACKAGE_NAME_CHARS = "abcdefghijklmnopqrstuvwxyz0123456789._-"
_PACKAGE_NAME_EDGES = "abcdefghijklmnopqrstuvwxyz0123456789"

PyWheelsInfo = provider(
    doc = """Installed wheel records used by venv assembly and image layering.

Each element of `wheels` describes one wheel in the transitive closure of a
target. Every record carries the complete installed tree. Repository-inspected
wheels also carry their site-packages layout and console scripts; source-built
wheels may leave that analysis-time metadata empty.

Venv rules project known layouts and generate console-script wrappers. Image
rules use `install_tree` to retain each wheel as a package leaf independently
of whether its metadata was available during analysis.
""",
    fields = {
        "wheels": """Depset of wheel record structs, one per wheel in the transitive closure. rules_py aggregates this field in
postorder. Producers must use `default` or `postorder`, the orders Bazel permits
in that aggregate. For collision classes that select one claimant, permissive
handling gives the later distinct element in the flattened sequence precedence.
Duplicate dependency edges do not create another precedence position. Fields:
  * `top_levels`: tuple[str] — complete set of immediate `site-packages`
    entry names when nonempty; an empty tuple means the layout is unknown.
  * `top_level_dirs`: tuple[str] — subset of non-metadata top_levels that
    are directories in the RECORD-derived install tree rather than single-file
    modules.
  * `namespace_top_levels`: tuple[str] — subset of top_levels that are PEP 420 namespace packages.
  * `namespace_entries`: tuple[str] — `/`-joined paths of the concrete entries beneath
    the namespace top-levels (e.g. `jaraco/functools`), used to materialise a merged
    namespace directory out of per-entry symlinks. May be absent on structs from
    older producers; consumers use `getattr` with a `()` default.
  * `namespace_dirs`: tuple[str] — implicit-namespace directory skeleton under the
    namespace top-levels (site-packages-relative `/`-joined paths). May be absent
    on structs from older producers; consumers use `getattr` with a `()` default.
  * `regular_roots`: tuple[str] — minimal directories under the namespace
    top-levels carrying an `__init__.py`. Cross-referencing a wheel's
    `regular_roots` with another wheel's `namespace_dirs` detects regular
    packages spanning wheels, which venv assembly must physically merge.
    May be absent on structs from older producers.
  * `native_roots`: tuple[str] — collision-relevant top-level directories,
    namespace directories, and regular roots containing RECORD entries with
    native-library suffixes. Extension modules named with an interpreter or
    ABI tag (`*.cpython-312-darwin.so`, `*.abi3.so`) count only when the
    wheel also ships another native file, such as a bundled shared library.
    A colliding root in this set cannot be copied into a merge tree without
    changing the library's physical origin.
  * `site_packages_rfpath`: str — runfiles-root-relative path to the wheel's site-packages.
  * `console_scripts`: tuple[str] — entry points encoded as `"name=module:func"`.
  * `data_files`: tuple[str] — PEP 427 `.data/data/` prefix-relative install
    paths (e.g. `share/jupyter/...`), projected into the venv prefix. Must
    enumerate the wheel's prefix tree completely: venv assembly binds a whole
    directory when one wheel owns everything resolved beneath it, so an
    undeclared sibling file in that directory is still exposed under
    `sys.prefix`. Validated by `make_wheel_record`. May be absent on structs
    from older producers; consumers use `getattr` with `()`.
  * `install_tree`: File — complete installed wheel tree.
  * `site_packages_subdir`: str — directory of `install_tree` that holds
    site-packages; empty when that is the root of the tree. It is where
    `site_packages_rfpath` points inside the tree. Absent on structs from older
    producers; consumers read it through `site_packages_subdir_of`.
  * `data_subdir`: str — directory of `install_tree` the `data_files` paths are
    relative to; empty when that is the root of the tree. May be absent on
    structs from older producers; consumers use `getattr` with `""`.
  * `package_name`: str — the distribution name of the wheel, as PEP 503 spells
    it; `None` when its producer does not know it.
  * `tl_claims`, `metadata_top_levels`, `cs_claims`: derived fields
    precomputed by `make_wheel_record` so venv assembly's collision
    resolution does per-wheel parsing once instead of per consuming binary.
    Each `tl_claims` entry carries the top-level's namespace, directory,
    native-root, namespace-entry, and namespace-directory facts.

The rules of this repository build their records with the private
`make_wheel_record`; a rule elsewhere builds its own with `py_wheel_record`.
Both precompute the derived fields so they are present and consistent with
the raw ones.
""",
    },
)

def _validate_data_files(data_files, site_packages_rfpath, install_tree):
    """Reject data paths venv assembly could not turn into a prefix output.

    Runs once per wheel here rather than once per consuming venv: every path
    becomes a `ctx.actions.declare_symlink` under the prefix, so an empty, `.`,
    or `..` component would escape it or synthesise a phantom parent output. An
    absolute path is caught by the same test — it splits to a leading empty
    segment.

    Not routed through `package_collisions`: a path like this is a malformed
    record, not a contested name, and `"ignore"` must not let it through.
    """
    if not data_files:
        return
    if install_tree == None:
        fail(("wheel {} declares data files but no `install_tree`; the prefix " +
              "projection resolves each data path inside that tree, and " +
              "`py_pex_binary` packages it from there.").format(site_packages_rfpath))
    for path in data_files:
        for seg in path.split("/"):
            if seg and seg not in (".", ".."):
                continue
            fail(("wheel {} declares the data file `{}`, which escapes the virtual " +
                  "environment prefix. PEP 427 `.data/data/` paths must be relative " +
                  "and free of `.`/`..` components.").format(site_packages_rfpath, path))

def _validate_subdir(value, param):
    """Reject a directory of the install tree that does not stay inside it.

    An empty value is the root of the tree. Anything else splits like a data
    path: an empty, `.`, or `..` component would take a consumer that joins it
    onto `install_tree.path` out of the tree.
    """
    if not value:
        return
    for seg in value.split("/"):
        if seg and seg not in (".", ".."):
            continue
        fail(("`{}` must be a directory inside the install tree, free of empty, " +
              "`.` and `..` components; got `{}`").format(param, value))

def _runfiles_path(file):
    """The path of a file from the root of the runfiles tree."""
    short_path = file.short_path
    if short_path.startswith("../"):
        return short_path[3:]
    return "_main/" + short_path

def site_packages_rfpath_of(install_tree, site_packages_subdir):
    """The runfiles path of a wheel's site-packages inside its install tree.

    A file of the main workspace lives under `_main` in the runfiles tree and
    one of another repository under that repository's name, which is also how
    `py_image_layer` places files.

    Args:
        install_tree: File. The directory artifact a wheel was installed into.
        site_packages_subdir: str. Directory of the tree that holds
            site-packages; empty when that is the root of the tree.

    Returns:
        The path of that directory from the root of the runfiles tree.
    """
    root = _runfiles_path(install_tree)
    return root + "/" + site_packages_subdir if site_packages_subdir else root

def _normalized_package_name(name):
    """Check a distribution name and return it as PEP 503 spells it."""
    name = name.lower()
    if not name or any([char not in _PACKAGE_NAME_CHARS for char in name.elems()]):
        fail("not a distribution name: `{}`".format(name))
    if name[0] not in _PACKAGE_NAME_EDGES or name[-1] not in _PACKAGE_NAME_EDGES:
        fail("a distribution name starts and ends with a letter or a digit: `{}`".format(name))
    return "-".join([
        part
        for part in name.replace("_", "-").replace(".", "-").split("-")
        if part
    ])

def _record_segments(record_paths):
    """The segment lists of a wheel's RECORD entries that stay inside the tree.

    Some wheels list `../../bin/...` scripts in RECORD; like the wheel
    repository, this drops every entry whose first segment is empty, `.` or
    `..` instead of failing on it.
    """
    return [
        segments
        for segments in [path.split("/") for path in record_paths]
        if segments[0] and segments[0] not in (".", "..")
    ]

def make_wheel_record(
        *,
        site_packages_rfpath,
        install_tree = None,
        top_levels = (),
        top_level_dirs = (),
        namespace_top_levels = (),
        namespace_entries = (),
        namespace_dirs = (),
        regular_roots = (),
        native_roots = (),
        console_scripts = (),
        data_files = (),
        package_name = None,
        site_packages_subdir = None,
        data_subdir = ""):
    """Build one PyWheelsInfo wheel record.

    Precomputes the collision-resolution claim structs that venv assembly
    consumes, so parsing happens once per wheel rather than per consuming
    binary. See the PyWheelsInfo field docs for the raw fields' semantics.

    Args:
        site_packages_rfpath: runfiles-root-relative path to the wheel's site-packages.
        install_tree: File holding the complete installed wheel tree.
        top_levels: immediate site-packages entry names; empty means unknown layout.
        top_level_dirs: directory-valued non-metadata top-level entries.
        namespace_top_levels: subset of top_levels that are PEP 420 namespaces.
        namespace_entries: concrete `/`-joined entries beneath the namespace top-levels.
        namespace_dirs: implicit-namespace directory skeleton under the top-levels.
        regular_roots: minimal `__init__.py`-carrying directories under the top-levels.
        native_roots: collision-relevant roots containing native-library entries.
        console_scripts: entry points encoded as `"name=module:func"`.
        data_files: PEP 427 `.data/data/` install paths relative to `data_subdir`.
            Must be the wheel's complete prefix tree (see the PyWheelsInfo field
            docs).
        package_name: the distribution name of the wheel, already spelled as
            PEP 503 spells it.
        site_packages_subdir: directory of `install_tree` that holds site-packages.
            When given, `site_packages_rfpath` has to be where it points inside
            the tree.
        data_subdir: directory of `install_tree` that the data files are relative to.

    Returns:
        A struct for PyWheelsInfo.wheels.
    """
    _validate_data_files(data_files, site_packages_rfpath, install_tree)
    if package_name != None and _normalized_package_name(package_name) != package_name:
        fail("package_name is not spelled as PEP 503 spells it: `{}`".format(package_name))
    _validate_subdir(data_subdir, "data_subdir")
    if site_packages_subdir != None:
        _validate_subdir(site_packages_subdir, "site_packages_subdir")
        if install_tree == None:
            fail("a wheel record with `site_packages_subdir` needs its `install_tree`")
        expected = site_packages_rfpath_of(install_tree, site_packages_subdir)
        if site_packages_rfpath != expected:
            fail(("site_packages_rfpath `{}` is not where `site_packages_subdir` `{}` " +
                  "points inside the install tree: `{}`").format(
                site_packages_rfpath,
                site_packages_subdir,
                expected,
            ))

    ns_set = set(namespace_top_levels)
    top_level_dir_set = set(top_level_dirs)
    native_root_set = set(native_roots)
    ns_entries_by_tl = {}
    for entry in namespace_entries:
        ns_entries_by_tl.setdefault(entry.split("/")[0], []).append(entry)
    ns_dirs_by_tl = {}
    for directory in namespace_dirs:
        ns_dirs_by_tl.setdefault(directory.split("/")[0], []).append(directory)

    tl_claims = []
    metadata_top_levels = []
    for tl in top_levels:
        if tl.endswith(".dist-info") or tl.endswith(".egg-info"):
            metadata_top_levels.append(tl)
            continue
        tl_claims.append((tl, struct(
            site_packages = site_packages_rfpath,
            is_ns = tl in ns_set,
            is_dir = tl in top_level_dir_set,
            is_native = tl in native_root_set,
            ns_entries = tuple(ns_entries_by_tl.get(tl, [])),
            ns_dirs = tuple(ns_dirs_by_tl.get(tl, [])),
        )))

    cs_claims = []
    for entry in console_scripts:
        # Entry encoding: "name=module:func".
        if "=" not in entry:
            continue
        name, _, target = entry.partition("=")
        if ":" not in target:
            continue
        module, _, func = target.partition(":")
        name = name.strip()
        module = module.strip()
        func = func.strip()
        if not name or not module or not func:
            continue
        cs_claims.append((name, struct(
            site_packages = site_packages_rfpath,
            module = module,
            func = func,
        )))

    return struct(
        top_levels = tuple(top_levels),
        top_level_dirs = tuple(top_level_dirs),
        namespace_top_levels = tuple(namespace_top_levels),
        namespace_entries = tuple(namespace_entries),
        namespace_dirs = tuple(namespace_dirs),
        regular_roots = tuple(regular_roots),
        native_roots = tuple(native_roots),
        site_packages_rfpath = site_packages_rfpath,
        console_scripts = tuple(console_scripts),
        data_files = tuple(data_files),
        install_tree = install_tree,
        package_name = package_name,
        site_packages_subdir = site_packages_subdir,
        data_subdir = data_subdir,
        tl_claims = tuple(tl_claims),
        metadata_top_levels = tuple(metadata_top_levels),
        cs_claims = tuple(cs_claims),
    )

def py_wheel_record(
        *,
        install_tree,
        package_name,
        site_packages_subdir,
        record_paths = (),
        data_subdir = "",
        data_files = (),
        console_scripts = ()):
    """Build one PyWheelsInfo wheel record for a rule that installs a wheel its own way.

    The tree the rule installed, the site-packages directory inside it and the
    wheel's RECORD entries are all the rule has to know. The record's path and
    collision fields are derived from them here, so they cannot disagree with
    the tree. See the PyWheelsInfo field docs for what each one means to the
    consuming rules.

    Args:
        install_tree: File. The directory artifact the rule installed the wheel into.
        package_name: str. The distribution name of the wheel. The record carries it
            as PEP 503 spells it.
        site_packages_subdir: str. Directory of `install_tree` that holds
            site-packages; empty when that is the root of the tree.
        record_paths: sequence of str. The wheel's site-packages entries as RECORD
            lists them. Entries that escape the install tree are ignored. Empty
            leaves the layout unknown, and a consuming venv resolves the wheel
            through its `.pth` file.
        data_subdir: str. Directory of `install_tree` that the `data_files` paths
            are relative to; empty when that is the root of the tree.
        data_files: sequence of str. PEP 427 `.data/data/` paths relative to
            `data_subdir`. Must be the wheel's complete prefix tree (see the
            PyWheelsInfo field docs).
        console_scripts: sequence of str. Entry points encoded as `"name=module:func"`.

    Returns:
        A struct for PyWheelsInfo.wheels.
    """
    layout = derive_layout(_record_segments(record_paths))
    return make_wheel_record(
        top_levels = layout.top_levels,
        top_level_dirs = layout.top_level_dirs,
        namespace_top_levels = layout.namespace_top_levels,
        namespace_entries = layout.namespace_entries,
        namespace_dirs = layout.namespace_dirs,
        regular_roots = layout.regular_roots,
        native_roots = layout.native_roots,
        site_packages_rfpath = site_packages_rfpath_of(install_tree, site_packages_subdir),
        install_tree = install_tree,
        console_scripts = console_scripts,
        data_files = data_files,
        package_name = _normalized_package_name(package_name),
        site_packages_subdir = site_packages_subdir,
        data_subdir = data_subdir,
    )

def site_packages_subdir_of(wheel):
    """The directory of a wheel's install tree that holds site-packages.

    Records built before `site_packages_subdir` existed all come from trees
    laid out as `lib/<python>/site-packages`, so that is what the last three
    segments of their path are taken to be.

    Args:
        wheel: a record of `PyWheelsInfo.wheels`.

    Returns:
        The directory inside the wheel's `install_tree`; an empty string when
        site-packages is the root of the tree.
    """
    subdir = getattr(wheel, "site_packages_subdir", None)
    if subdir != None:
        return subdir
    return "/".join(wheel.site_packages_rfpath.rsplit("/", 3)[1:])
