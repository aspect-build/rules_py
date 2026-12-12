"""The public py_library, which adds the lazy-import graph to the rule.

A legacy macro on purpose: a symbolic macro receives an inherited configurable
attribute such as `deps` as a `select()` even when it was given a list, so it
could never derive the `.lazy` node's deps.
"""

load(":lazy_graph.bzl", "HAS_DORMANT_DEPS", "LAZY_DEPS_ENABLED", "declare_lazy_leaf", "declare_lazy_node", "dep_labels", "is_select")
load(":py_library.bzl", _py_library_rule = "py_library")
load(":py_unpacked_wheel.bzl", _py_unpacked_wheel_rule = "py_unpacked_wheel")

def py_library(name, lazy_deps = [], type_deps = [], **kwargs):
    """A Python library: sources, their deps, and the imports they leave out of the build graph.

    `deps` are imports run when a module loads; they must be acyclic. Two more
    attributes name imports Python resolves later, which may form cycles.

    With `--experimental_dormant_deps` and `--@rules_py//py:enable_lazy_deps`,
    they become dormant dependencies of a sibling `<name>.lazy` node (tagged
    `manual`), which records them without an edge and summarizes those
    reachable through `deps`. Without both flags, `lazy_deps` join `deps` and
    `type_deps` join `pyi_deps`, so a build behaves as if they had been listed
    there: an acyclic one works, a cyclic one fails as it always has.

    A `py_binary`, `py_test` or `py_venv` that depends on the library
    materializes the `lazy_deps` its `deps` reach: they join its runfiles,
    `sys.path` and venv like any other dependency, so a deferred import
    resolves hermetically. Their `type_deps` reach only its type-checking
    fields, never its runfiles. Since materialization follows one lazy edge, an
    executable fails analysis when a library its lazy graph reaches lists a
    lazy dependency that nothing else in its closure brings, and names what to
    add. The graph reaches the deps of the executable's repository that are
    not behind a `select()`; the `lazy_deps` of any other library are not
    materialized, and its deferred imports fail at run time.

    The node of a library points at `<dep>.lazy` for each dep of the same
    repository. Deps of other repositories (wheels, `rules_python` targets,
    libraries of other modules) and a `select()` in `deps` are left out. A dep
    of the same repository that is not a `py_library`, such as an alias or a
    `rules_python` or proto target, needs a `<dep>.lazy` beside it: an alias to
    the node of the library it stands for, or to `@rules_py//py:no_lazy_graph`.

    Args:
        name: Name of the library.
        lazy_deps: Libraries imported inside function bodies, which may form
            cycles with this one. Until materialization can follow one lazy edge
            to the next, list the transitive closure: if `:b` lazily imports
            `:c`, a library that lazily imports `:b` lists both.
        type_deps: Libraries imported only under `if TYPE_CHECKING:`, which may
            form cycles with this one. The library itself cannot consume them:
            consuming means depending, and a library that depended on a module
            that imports it back would be the very cycle Bazel rejects, so
            under `--experimental_dormant_deps` a library with `type_deps`
            skips its own type check by default (an explicit `type_check = True`
            overrides). They are consumed by a terminal target, one nothing
            else depends on: a `py_binary` or `py_test` materializes them into
            `PyInfo.transitive_pyi_files`, `PyInfo.pyi_imports`, and
            `ImportDirsInfo.pyi_import_dirs` — feeding `--@rules_py//py:type_check`
            on the executable the same way `pyi_deps` do — and a `py_venv`
            carries them in the same fields of `VirtualenvInfo` and
            `ImportDirsInfo`; they never reach runfiles. The same one-edge
            limit as `lazy_deps` applies, but nothing checks it: a missing
            entry only hides types from the checker.
        **kwargs: Attributes of the `py_library` rule: `srcs`, `deps`,
            `pyi_deps`, `pyi_srcs`, `data`, `imports`, `resolutions`,
            `type_check`, `virtual_deps` and the common attributes.
    """
    if not HAS_DORMANT_DEPS:
        kwargs["deps"] = _plus(kwargs.get("deps"), lazy_deps)
        kwargs["pyi_deps"] = _plus(kwargs.get("pyi_deps"), type_deps)
        _py_library_rule(name = name, **kwargs)
        return

    lazy_deps = lazy_deps or []
    eager_deps = kwargs.pop("deps", None)
    deps = eager_deps
    if lazy_deps:
        deps = _plus(deps, select({
            LAZY_DEPS_ENABLED: [],
            "//conditions:default": lazy_deps,
        }))
    type_deps = type_deps or []
    pyi_deps = kwargs.pop("pyi_deps", None)
    if type_deps:
        pyi_deps = _plus(pyi_deps, select({
            LAZY_DEPS_ENABLED: [],
            "//conditions:default": type_deps,
        }))
    if pyi_deps != None:
        kwargs["pyi_deps"] = pyi_deps
    if lazy_deps or type_deps:
        # A library's dormant lazy_deps and type_deps are not in its dependency
        # graph until an executable materializes them, so its imports of them
        # can't be checked here.
        kwargs.setdefault("type_check", False)
    _py_library_rule(
        name = name,
        deps = deps,
        lazy_dep_labels = [str(native.package_relative_label(dep)) for dep in lazy_deps],
        lazy_untraced = is_select(eager_deps),
        dep_labels = dep_labels(eager_deps),
        **kwargs
    )
    declare_lazy_node(
        name,
        eager_deps,
        lazy_deps = lazy_deps,
        type_deps = type_deps,
        visibility = kwargs.get("visibility"),
        testonly = kwargs.get("testonly"),
    )

def _plus(base, extra):
    if not extra:
        return base
    if base == None:
        return extra
    return base + extra

def _py_unpacked_wheel_impl(name, visibility, testonly, **kwargs):
    _py_unpacked_wheel_rule(name = name, visibility = visibility, testonly = testonly, **kwargs)

    # deps may name it; it has no lazy imports, so its node is the empty one.
    declare_lazy_leaf(name, visibility, testonly)

py_unpacked_wheel = macro(
    doc = "A wheel unpacked for use in `deps`; under `--experimental_dormant_deps` it also declares `<name>.lazy` as the empty node.",
    implementation = _py_unpacked_wheel_impl,
    inherit_attrs = _py_unpacked_wheel_rule,
)
