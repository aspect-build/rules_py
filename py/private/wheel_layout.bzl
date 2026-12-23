"""Site-packages layout of a wheel, derived from its RECORD entries."""

def is_tagged_extension_module(filename):
    """True for a Python extension module named with an interpreter or ABI tag."""
    stem, dot, suffix = filename.rpartition(".")
    if not dot or suffix not in ("so", "pyd"):
        return False
    _, tag_dot, tag = stem.rpartition(".")
    if not tag_dot or not tag:
        return False
    if tag == "abi3":
        return True
    if suffix == "so":
        return tag.startswith(("cpython-", "pypy", "graalpy"))
    return tag.startswith("cp") and tag[2:3].isdigit()

def native_roots_for_segments(segments, collision_roots = ()):
    """Return collision roots whose relocation can break a native file.

    A native library resolves sibling assets from its on-disk origin. Every
    top-level directory containing one is collision-relevant, as is any
    RECORD-derived namespace directory or regular root beneath a namespace
    that contains it.
    Top-level native modules have no directory root and never participate in
    directory merges.
    """
    if len(segments) < 2:
        return []
    filename = segments[-1]
    _, so_separator, so_version = filename.partition(".so.")
    if not (
        filename.endswith(".so") or
        (so_separator and so_version and so_version[0] in "0123456789") or
        filename.endswith(".pyd") or
        filename.endswith(".dylib") or
        filename.endswith(".dll")
    ):
        return []
    path = "/".join(segments)
    roots = [segments[0]]
    for root in collision_roots:
        if path.startswith(root + "/"):
            roots.append(root)
    return roots

def _namespace_dirs_and_roots(dirs_set, init_dirs, namespace_top_levels_set):
    """Split a wheel's directory skeleton into the implicit-namespace dirs
    and the minimal regular-package roots, restricted to the wheel's
    namespace top-levels.

    Walking from the top, content is an implicit-namespace portion until
    the first directory carrying an `__init__.py` — that directory is a
    "regular root" and everything below it is interior to a regular
    package.

      * namespace_dirs: the implicit-namespace skeleton, minus the depth-1
        entries already covered by namespace_top_levels
        (azure-core → []; azure-core-tracing-opentelemetry →
        ["azure/core", "azure/core/tracing", "azure/core/tracing/ext"]).
      * regular_roots: the minimal regular-package dirs (azure-core →
        ["azure/core"]).

    venv assembly cross-references these across wheels: a regular root
    appearing in another wheel's namespace skeleton means a regular
    package SPANS wheels — Python's namespace machinery cannot merge that,
    so the subtree must be physically merged. Dirs under regular
    top-levels are skipped (handled by the top-level collision policy).
    """
    namespace_dirs = []
    regular_roots = []
    for d in sorted(dirs_set):
        segments = d.split("/")
        if segments[0] not in namespace_top_levels_set:
            continue
        boundary = None
        for i in range(len(segments)):
            prefix = "/".join(segments[:i + 1])
            if prefix in init_dirs:
                boundary = prefix
                break
        if boundary == None:
            # Depth-1 entries are redundant with namespace_top_levels
            # (regular roots are always depth >= 2, so the cross-wheel
            # scan never consults them) — dropping them keeps wheels with
            # only a `<pkg>.libs/` shared-library dir attr-free.
            if len(segments) >= 2:
                namespace_dirs.append(d)
        elif boundary == d:
            regular_roots.append(d)
    return namespace_dirs, regular_roots

def derive_layout(record_segments):
    """Derive the site-packages layout from filtered RECORD segment lists.

    `record_segments` are site-packages-relative paths (install-root escapes
    already dropped). Run once at extraction, and again at analysis time only
    when wheel consumers disagree on exclusions. Removing an `__init__.py`, or
    the last file under a top-level, reclassifies namespace/regular and drops
    stale entries instead of leaving the advertised topology inconsistent.

    A wheel whose only native files are extension modules named with an
    interpreter or ABI tag (`errors.cpython-312-darwin.so`, `_message.abi3.so`)
    reports no native roots: the import system finds those modules, and a merge
    copies them along with their siblings. Any other native file, such as a
    library bundled under `<dist>.libs/` or `.dylibs/` that an extension module
    links relative to its own origin, keeps every native root of the wheel.
    """

    # First path segment = top-level name. Track which top-levels have a direct
    # `<toplevel>/__init__.py` (regular packages); the complement are PEP 420
    # namespaces. Also record the directory skeleton, which dirs hold an
    # `__init__.py`, and which files are native.
    top_levels_set = set()
    regular_top_levels = set()
    dirs_set = set()
    init_dirs = set()
    native_segments = []
    for segments in record_segments:
        first_segment = segments[0]
        top_levels_set.add(first_segment)
        if len(segments) == 1 or segments[1] == "__init__.py":
            regular_top_levels.add(first_segment)
        if native_roots_for_segments(segments):
            native_segments.append(segments)
        for i in range(1, len(segments)):
            dirs_set.add("/".join(segments[:i]))
        if len(segments) >= 2 and segments[-1] == "__init__.py":
            init_dirs.add("/".join(segments[:-1]))

    top_level_dirs = sorted([
        tl
        for tl in top_levels_set
        if (tl in dirs_set and
            not tl.endswith(".dist-info") and
            not tl.endswith(".egg-info"))
    ])

    namespaces = sorted([
        tl
        for tl in top_levels_set
        if (tl not in regular_top_levels and
            not tl.endswith(".dist-info") and
            not tl.endswith(".egg-info"))
    ])
    namespace_set = set(namespaces)

    # Namespace entries: for each path under a namespace top-level, descend to
    # the shallowest concrete prefix — a dir with a direct `__init__.py`, or the
    # file itself. Nested namespaces (`google/cloud/storage/…`) recurse.
    namespace_entries_set = set()
    for segments in record_segments:
        if segments[0] not in namespace_set:
            continue
        for depth in range(2, len(segments) + 1):
            prefix = "/".join(segments[:depth])
            if depth == len(segments) or prefix in init_dirs:
                namespace_entries_set.add(prefix)
                break

    namespace_entries = sorted(namespace_entries_set)

    namespace_dirs, regular_roots = _namespace_dirs_and_roots(dirs_set, init_dirs, namespace_set)

    bundles_shared_libraries = any([
        not is_tagged_extension_module(segments[-1])
        for segments in native_segments
    ])
    native_roots = set()
    for segments in native_segments:
        if not bundles_shared_libraries and is_tagged_extension_module(segments[-1]):
            continue
        for root in native_roots_for_segments(segments, namespace_dirs + regular_roots):
            native_roots.add(root)

    return struct(
        top_levels = sorted(top_levels_set),
        top_level_dirs = top_level_dirs,
        namespace_top_levels = namespaces,
        namespace_entries = namespace_entries,
        namespace_dirs = namespace_dirs,
        regular_roots = regular_roots,
        native_roots = sorted(native_roots),
    )
