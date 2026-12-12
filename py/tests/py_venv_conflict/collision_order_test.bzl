"""Tests for permissive wheel-collision precedence."""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")
load("@bazel_skylib//rules:build_test.bzl", "build_test")
load("//py:defs.bzl", "py_binary", "py_library", "py_test")
load("//py/private:import_dirs_info.bzl", "ImportDirsInfo")
load("//py/private:providers.bzl", "PyWheelsInfo", "make_wheel_record")
load("//py/private:pth.bzl", "own_import_dirs")
load("//py/private:py_info.bzl", "PyInfo")
load("//py/private/py_venv:defs.bzl", "py_venv")
load("//py/private/toolchain:types.bzl", "PY_TOOLCHAIN")
load("//py/tests:analysis_failure_test.bzl", "analysis_failure_test")

def _mixed_wheel_impl(ctx):
    py_runtime = ctx.toolchains[PY_TOOLCHAIN].py3_runtime
    install_tree = ctx.actions.declare_directory(ctx.label.name + ".install")
    major = py_runtime.interpreter_version_info.major
    minor = py_runtime.interpreter_version_info.minor
    if ctx.attr.kind == "regular":
        command = """
set -eu
site="$1/lib/python$2.$3/site-packages"
mkdir -p "$site/mixed_top"
printf '' > "$site/mixed_top/__init__.py"
printf 'VALUE = "regular"\n' > "$site/mixed_top/from_regular.py"
"""
        top_levels = ("mixed_top",)
        namespace_top_levels = ()
        namespace_entries = ()
        namespace_dirs = ()
        regular_roots = ()
    else:
        command = """
set -eu
site="$1/lib/python$2.$3/site-packages"
mkdir -p "$site/mixed_top"
printf 'VALUE = "namespace"\n' > "$site/mixed_top/from_namespace.py"
"""
        top_levels = ("mixed_top",)
        namespace_top_levels = ("mixed_top",)
        namespace_entries = ("mixed_top/from_namespace.py",)
        namespace_dirs = ()
        regular_roots = ()
    ctx.actions.run_shell(
        outputs = [install_tree],
        command = command,
        arguments = [install_tree.path, str(major), str(minor)],
    )
    site_packages = "/".join([
        segment
        for segment in [
            ctx.label.repo_name or ctx.workspace_name,
            ctx.label.package,
            install_tree.basename,
        ]
        if segment
    ] + ["lib/python{}.{}/site-packages".format(major, minor)])
    wheel = make_wheel_record(
        top_levels = top_levels,
        namespace_top_levels = namespace_top_levels,
        namespace_entries = namespace_entries,
        namespace_dirs = namespace_dirs,
        regular_roots = regular_roots,
        site_packages_rfpath = site_packages,
        install_tree = install_tree,
    )
    return [
        DefaultInfo(
            files = depset([install_tree]),
            runfiles = ctx.runfiles(files = [install_tree]),
        ),
        PyInfo(
            imports = depset([site_packages]),
            transitive_pyi_files = depset(),
            transitive_sources = depset([install_tree]),
            virtual_dependencies = depset(),
            virtual_resolutions = depset(),
        ),
        ImportDirsInfo(
            import_dirs = depset(own_import_dirs([site_packages], [install_tree], ctx.workspace_name)),
            pyi_import_dirs = depset(),
        ),
        PyWheelsInfo(wheels = depset([wheel])),
    ]

_mixed_wheel = rule(
    implementation = _mixed_wheel_impl,
    attrs = {"kind": attr.string(mandatory = True)},
    toolchains = [PY_TOOLCHAIN],
)

def _wheel_impl(ctx):
    py_runtime = ctx.toolchains[PY_TOOLCHAIN].py3_runtime
    install_tree = ctx.actions.declare_directory(ctx.label.name + ".install")
    major = py_runtime.interpreter_version_info.major
    minor = py_runtime.interpreter_version_info.minor
    command = """
set -eu
site="$1/lib/python$2.$3/site-packages"
metadata="$site/$6"
mkdir -p "$metadata"
printf 'Metadata-Version: 2.1\nName: collision-%s\nVersion: 1.0\nSummary: %s\n' "$5" "$7" > "$metadata/METADATA"
"""
    metadata_name = ctx.attr.metadata_name or "collision_{}-1.0.dist-info".format(ctx.attr.value)
    top_levels = (metadata_name,)
    top_level_dirs = ()
    namespace_top_levels = ()
    namespace_entries = ()
    native_roots = ()
    console_scripts = ()
    if not ctx.attr.metadata_only:
        command += """
mkdir -p "$site/collision_namespace"
printf 'VALUE = %s\n' "$4" > "$site/collision_namespace/shared.py"
printf 'VALUE = %s\n\ndef main():\n    print(VALUE)\n' "$4" > "$site/collision_namespace/$5.py"
"""
        top_levels = ("collision_namespace", metadata_name)
        top_level_dirs = ("collision_namespace",)
        namespace_top_levels = ("collision_namespace",)
        namespace_entries = (
            "collision_namespace/shared.py",
            "collision_namespace/{}.py".format(ctx.attr.value),
        )
    if ctx.attr.ordinary:
        command += """
printf 'VALUE = %s\n' "$4" > "$site/collision_order.py"
"""
        top_levels += ("collision_order.py",)
        console_scripts = ("collision-order=collision_namespace.{}:main".format(ctx.attr.value),)
    if ctx.attr.regular:
        command += """
mkdir -p "$site/collision_order"
printf '' > "$site/collision_order/__init__.py"
printf 'from pathlib import Path\n\nVALUE = %s\n\ndef sibling_value():\n    return (Path(__file__).resolve().parent.parent / "collision_order.libs" / "marker.txt").read_text()\n' "$4" > "$site/collision_order/$5.py"
"""
        top_levels += ("collision_order",)
        top_level_dirs += ("collision_order",)
    if ctx.attr.extend_path:
        if not ctx.attr.regular:
            fail("extend_path requires regular")
        command += """
printf 'from pkgutil import extend_path\n__path__ = extend_path(__path__, __name__)\n' > "$site/collision_order/__init__.py"
"""
    if ctx.attr.native_root:
        command += """
mkdir -p "$site/collision_order.libs"
printf '%s' "$5" > "$site/collision_order.libs/marker.txt"
"""
        top_levels += ("collision_order.libs",)
        top_level_dirs += ("collision_order.libs",)
        native_roots = ("collision_order",)
    if ctx.attr.script_only:
        command += """
printf 'def main():\n    print(%s)\n' "$4" > "$site/collision_script_$5.py"
"""
        top_levels += ("collision_script_{}.py".format(ctx.attr.value),)
        console_scripts = ("collision-order=collision_script_{}:main".format(ctx.attr.value),)
    if ctx.attr.native_namespace:
        command += """
mkdir -p "$site/collision_order"
printf 'VALUE = %s\n' "$4" > "$site/collision_order/$5.py"
printf 'native' > "$site/collision_order/native_extension.so"
"""
        top_levels += ("collision_order",)
        top_level_dirs += ("collision_order",)
        namespace_top_levels += ("collision_order",)
        namespace_entries += (
            "collision_order/{}.py".format(ctx.attr.value),
            "collision_order/native_extension.so",
        )
        native_roots = ("collision_order",)
    ctx.actions.run_shell(
        outputs = [install_tree],
        command = command,
        arguments = [
            install_tree.path,
            str(major),
            str(minor),
            json.encode(ctx.attr.value),
            ctx.attr.value,
            metadata_name,
            ctx.label.name,
        ],
    )
    site_packages = "/".join([
        segment
        for segment in [
            ctx.label.repo_name or ctx.workspace_name,
            ctx.label.package,
            install_tree.basename,
        ]
        if segment
    ] + ["lib/python{}.{}/site-packages".format(major, minor)])
    wheel = make_wheel_record(
        top_levels = top_levels,
        top_level_dirs = top_level_dirs,
        namespace_top_levels = namespace_top_levels,
        namespace_entries = namespace_entries,
        native_roots = native_roots,
        site_packages_rfpath = site_packages,
        console_scripts = console_scripts,
        install_tree = install_tree,
    )
    return [
        DefaultInfo(
            files = depset([install_tree]),
            runfiles = ctx.runfiles(files = [install_tree]),
        ),
        PyInfo(
            imports = depset([site_packages]),
            transitive_pyi_files = depset(),
            transitive_sources = depset([install_tree]),
            virtual_dependencies = depset(),
            virtual_resolutions = depset(),
        ),
        ImportDirsInfo(
            import_dirs = depset(own_import_dirs([site_packages], [install_tree], ctx.workspace_name)),
            pyi_import_dirs = depset(),
        ),
        PyWheelsInfo(wheels = depset([wheel])),
    ]

_wheel = rule(
    implementation = _wheel_impl,
    attrs = {
        "metadata_name": attr.string(),
        "metadata_only": attr.bool(),
        "extend_path": attr.bool(),
        "native_namespace": attr.bool(),
        "native_root": attr.bool(),
        "ordinary": attr.bool(),
        "regular": attr.bool(),
        "script_only": attr.bool(),
        "value": attr.string(mandatory = True),
    },
    toolchains = [PY_TOOLCHAIN],
)

def _windows_pth_order_test_impl(ctx):
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    pth_name = "{}.pth".format(target.label.name)
    contents = [
        action.content
        for action in analysistest.target_actions(env)
        if action.mnemonic == "FileWrite" and
           [out for out in action.outputs.to_list() if out.basename == pth_name]
    ]
    asserts.equals(env, 1, len(contents), "expected one FileWrite for " + pth_name)
    lines = contents[0].splitlines() if contents else []

    def _first_line(install):
        for index, line in enumerate(lines):
            if "/{}/".format(install) in line:
                return index
        return -1

    first = _first_line("_collision_first.install")
    second = _first_line("_collision_second.install")
    asserts.true(env, first >= 0 and second >= 0, "both wheels must be on the .pth:\n" + "\n".join(lines))
    asserts.true(env, second < first, "the later claimant must come first on the .pth:\n" + "\n".join(lines))
    return analysistest.end(env)

# Windows projects no site-packages symlinks, so the `.pth` order alone picks
# the winner. It must match `later_direct_claimant_wins_test`'s.
_windows_pth_order_test = analysistest.make(
    _windows_pth_order_test_impl,
    config_settings = {
        "//command_line_option:platforms": [
            str(Label("//py/private/py_venv/tests:snapshot_platform_windows")),
        ],
    },
)

def collision_order_test_suite():
    _wheel(
        name = "_collision_first",
        ordinary = True,
        value = "first",
        tags = ["manual"],
    )
    _wheel(
        name = "_collision_second",
        ordinary = True,
        value = "second",
        tags = ["manual"],
    )
    py_library(
        name = "_collision_branch",
        deps = [":_collision_first"],
        tags = ["manual"],
    )
    py_test(
        name = "later_direct_claimant_wins_test",
        srcs = ["test_collision_order.py"],
        args = ["second"],
        include_console_scripts = True,
        main = "test_collision_order.py",
        package_collisions = "ignore",
        tags = ["skip-on-windows"],
        deps = [
            ":_collision_branch",
            ":_collision_second",
        ],
    )
    py_venv(
        name = "_collision_windows_venv",
        package_collisions = "ignore",
        tags = ["manual"],
        deps = [
            ":_collision_branch",
            ":_collision_second",
        ],
    )
    _windows_pth_order_test(
        name = "windows_later_claimant_first_on_pth_test",
        target_under_test = ":_collision_windows_venv",
    )

    # Runs on Windows too, where the `.pth` order alone picks the winner.
    py_test(
        name = "later_claimant_wins_import_test",
        srcs = ["test_collision_order_import.py"],
        args = ["second"],
        main = "test_collision_order_import.py",
        package_collisions = "ignore",
        deps = [
            ":_collision_branch",
            ":_collision_second",
        ],
    )
    py_test(
        name = "later_transitive_claimant_wins_test",
        srcs = ["test_collision_order.py"],
        args = ["first"],
        include_console_scripts = True,
        main = "test_collision_order.py",
        package_collisions = "ignore",
        tags = ["skip-on-windows"],
        deps = [
            ":_collision_second",
            ":_collision_branch",
        ],
    )
    py_binary(
        name = "_collision_error_binary",
        srcs = ["test_collision_order.py"],
        main = "test_collision_order.py",
        package_collisions = "error",
        tags = ["manual"],
        deps = [
            ":_collision_first",
            ":_collision_second",
        ],
    )
    analysis_failure_test(
        name = "collision_error_test",
        expected_error = "namespace entry `collision_namespace/shared.py`",
        target_under_test = ":_collision_error_binary",
    )

    _wheel(
        name = "_metadata_collision_second",
        metadata_name = "collision_first-1.0.dist-info",
        tags = ["manual"],
        value = "metadata_second",
    )
    py_binary(
        name = "_metadata_collision_error_binary",
        srcs = ["test_namespace_fallback.py"],
        main = "test_namespace_fallback.py",
        package_collisions = "ignore",
        tags = ["manual"],
        deps = [
            ":_collision_first",
            ":_metadata_collision_second",
        ],
    )
    analysis_failure_test(
        name = "metadata_collision_error_test",
        expected_error = "distribution metadata entry `collision_first-1.0.dist-info` selects",
        target_under_test = ":_metadata_collision_error_binary",
    )

    _wheel(
        name = "_metadata_suppressible_first",
        metadata_only = True,
        tags = ["manual"],
        value = "metadata_shared",
    )
    _wheel(
        name = "_metadata_suppressible_second",
        metadata_only = True,
        tags = ["manual"],
        value = "metadata_shared",
    )
    py_test(
        name = "metadata_collision_suppression_test",
        srcs = ["test_metadata_collision_suppression.py"],
        main = "test_metadata_collision_suppression.py",
        package_collisions = "ignore",
        # Windows puts every wheel's site-packages on sys.path, so the losing
        # wheel's `.dist-info` stays visible and `distributions()` finds both.
        tags = ["skip-on-windows"],
        deps = [
            ":_metadata_suppressible_first",
            ":_metadata_suppressible_second",
        ],
    )

    _wheel(
        name = "_namespace_first",
        value = "first",
        tags = ["manual"],
    )
    _wheel(
        name = "_namespace_second",
        value = "second",
        tags = ["manual"],
    )
    py_test(
        name = "namespace_fallback_order_test",
        srcs = ["test_namespace_fallback.py"],
        args = [
            "second",
            "first",
        ],
        main = "test_namespace_fallback.py",
        package_collisions = "ignore",
        tags = ["skip-on-windows"],
        deps = [
            ":_namespace_first",
            ":_namespace_second",
        ],
    )

    # Mixed namespace/regular collision: one wheel ships mixed_top/__init__.py
    # (regular), another ships mixed_top/from_namespace.py (namespace). Both
    # sub-modules must be importable after the physical merge.
    _mixed_wheel(
        name = "_mixed_regular_wheel",
        kind = "regular",
        tags = ["manual"],
    )
    _mixed_wheel(
        name = "_mixed_namespace_wheel",
        kind = "namespace",
        tags = ["manual"],
    )
    py_test(
        name = "mixed_ns_regular_test",
        # The checker sees each colliding wheel's copy separately; only the venv merges them.
        type_check = False,
        srcs = ["test_mixed_ns_regular.py"],
        main = "test_mixed_ns_regular.py",
        package_collisions = "warning",
        deps = [
            ":_mixed_namespace_wheel",
            ":_mixed_regular_wheel",
        ],
    )
    _wheel(
        name = "_regular_first",
        regular = True,
        value = "first",
        tags = ["manual"],
    )
    _wheel(
        name = "_regular_second",
        regular = True,
        value = "second",
        tags = ["manual"],
    )
    py_test(
        name = "regular_directory_union_test",
        # The checker sees each colliding wheel's copy separately; only the venv merges them.
        type_check = False,
        srcs = ["test_collision_union.py"],
        main = "test_collision_union.py",
        package_collisions = "ignore",
        deps = [
            ":_regular_first",
            ":_regular_second",
        ],
    )

    _wheel(
        name = "_native_regular_first",
        metadata_name = "collision_native-1.0.dist-info",
        metadata_only = True,
        regular = True,
        value = "first",
        tags = ["manual"],
    )
    _wheel(
        name = "_native_regular_second",
        metadata_name = "collision_native-1.0.dist-info",
        metadata_only = True,
        native_root = True,
        regular = True,
        value = "second",
        tags = ["manual"],
    )
    py_test(
        name = "native_directory_collision_test",
        # The checker sees each colliding wheel's copy separately; only the venv merges them.
        type_check = False,
        srcs = ["test_native_collision.py"],
        main = "test_native_collision.py",
        package_collisions = "ignore",
        tags = ["skip-on-windows"],
        deps = [
            ":_native_regular_first",
            ":_native_regular_second",
        ],
    )

    _wheel(
        name = "_native_namespace_regular_first",
        extend_path = True,
        regular = True,
        value = "first",
        tags = ["manual"],
    )
    _wheel(
        name = "_native_namespace_second",
        native_namespace = True,
        value = "second",
        tags = ["manual"],
    )
    py_test(
        name = "native_namespace_regular_first_collision_test",
        # The checker sees each colliding wheel's copy separately; only the venv merges them.
        type_check = False,
        srcs = ["test_native_top_level_collision.py"],
        main = "test_native_top_level_collision.py",
        package_collisions = "ignore",
        tags = ["skip-on-windows"],
        deps = [
            ":_native_namespace_regular_first",
            ":_native_namespace_second",
        ],
    )

    # Distinct-metadata native collision: the losing native claimant must
    # keep its .pth fallback (so the regular winner's extend_path __init__
    # can reach the graft) even when a third wheel places it before the
    # end of the global metadata-claimant order. Guards against computing
    # duplicate-metadata losers across all entries instead of per entry.
    _wheel(
        name = "_distinct_graft_regular",
        extend_path = True,
        metadata_only = True,
        regular = True,
        value = "dfirst",
        tags = ["manual"],
    )
    _wheel(
        name = "_distinct_graft_native",
        metadata_only = True,
        native_namespace = True,
        value = "dsecond",
        tags = ["manual"],
    )
    _wheel(
        name = "_distinct_graft_third",
        metadata_only = True,
        value = "dthird",
        tags = ["manual"],
    )
    py_test(
        name = "distinct_metadata_graft_test",
        # The checker sees each colliding wheel's copy separately; only the venv merges them.
        type_check = False,
        srcs = ["test_distinct_graft.py"],
        main = "test_distinct_graft.py",
        package_collisions = "ignore",
        tags = ["skip-on-windows"],
        deps = [
            ":_distinct_graft_regular",
            ":_distinct_graft_native",
            ":_distinct_graft_third",
        ],
    )

    # Legacy pkgutil namespace: both claimants are REGULAR (they ship
    # `__init__.py`), so `any_namespace` is false and the collision resolves
    # through the native branch. The winner's `__init__.py` nonetheless calls
    # `pkgutil.extend_path`, which grafts same-named directories off sys.path
    # onto `__path__` — so the loser must keep its fallback. Nothing in wheel
    # metadata distinguishes an extend_path package from a plain one, which is
    # why the native branch cannot suppress non-namespace losers.
    _wheel(
        name = "_extend_path_native_first",
        metadata_only = True,
        native_root = True,
        regular = True,
        value = "efirst",
        tags = ["manual"],
    )
    _wheel(
        name = "_extend_path_native_second",
        extend_path = True,
        metadata_only = True,
        native_root = True,
        regular = True,
        value = "esecond",
        tags = ["manual"],
    )
    py_test(
        name = "extend_path_regular_collision_test",
        # The checker sees each colliding wheel's copy separately; only the venv merges them.
        type_check = False,
        srcs = ["test_extend_path_regular.py"],
        main = "test_extend_path_regular.py",
        package_collisions = "ignore",
        tags = ["skip-on-windows"],
        deps = [
            ":_extend_path_native_first",
            ":_extend_path_native_second",
        ],
    )

    _wheel(
        name = "_native_duplicate_graft_first",
        metadata_name = "collision_native_graft-1.0.dist-info",
        metadata_only = True,
        native_namespace = True,
        value = "graft_first",
        tags = ["manual"],
    )
    _wheel(
        name = "_native_duplicate_graft_second",
        metadata_name = "collision_native_graft-1.0.dist-info",
        metadata_only = True,
        native_namespace = True,
        value = "graft_second",
        tags = ["manual"],
    )
    py_test(
        name = "native_duplicate_graft_collision_test",
        # The checker sees each colliding wheel's copy separately; only the venv merges them.
        type_check = False,
        srcs = ["test_native_duplicate_graft.py"],
        main = "test_native_duplicate_graft.py",
        package_collisions = "ignore",
        tags = ["skip-on-windows"],
        deps = [
            ":_native_namespace_regular_first",
            ":_native_duplicate_graft_first",
            ":_native_duplicate_graft_second",
        ],
    )

    _wheel(
        name = "_script_collision_first",
        metadata_only = True,
        script_only = True,
        value = "script_first",
        tags = ["manual"],
    )
    _wheel(
        name = "_script_collision_second",
        metadata_only = True,
        script_only = True,
        value = "script_second",
        tags = ["manual"],
    )
    py_binary(
        name = "_script_collision_internal_binary",
        # The checker sees each colliding wheel's copy separately; only the venv merges them.
        type_check = False,
        srcs = ["test_collision_order.py"],
        main = "test_collision_order.py",
        package_collisions = "error",
        tags = ["manual"],
        deps = [
            ":_script_collision_first",
            ":_script_collision_second",
        ],
    )
    build_test(
        name = "script_collision_ignored_without_wrappers_test",
        targets = [":_script_collision_internal_binary"],
    )
    py_binary(
        name = "_script_collision_opt_in_binary",
        srcs = ["test_collision_order.py"],
        include_console_scripts = True,
        main = "test_collision_order.py",
        package_collisions = "error",
        tags = ["manual"],
        deps = [
            ":_script_collision_first",
            ":_script_collision_second",
        ],
    )
    analysis_failure_test(
        name = "script_collision_opt_in_error_test",
        expected_error = "console script `collision-order`",
        target_under_test = ":_script_collision_opt_in_binary",
    )
    py_venv(
        name = "_script_collision_venv",
        srcs = ["test_collision_order.py"],
        package_collisions = "error",
        tags = ["manual"],
        deps = [
            ":_script_collision_first",
            ":_script_collision_second",
        ],
    )
    analysis_failure_test(
        name = "script_collision_error_test",
        expected_error = "console script `collision-order`",
        target_under_test = ":_script_collision_venv",
    )
