# buildifier: disable=module-docstring
load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts", "unittest")
load("@rules_cc//cc/common:cc_info.bzl", "CcInfo")
load("//py/private:py_info_interop.bzl", "RulesPythonPyInfo")
load("//py/private:py_library.bzl", _py_library = "py_library", py_library = "py_library_utils")

def _rules_python_stub_impl(_ctx):
    return [RulesPythonPyInfo(
        imports = depset(),
        transitive_sources = depset(),
    )]

_rules_python_stub = rule(implementation = _rules_python_stub_impl)

def _cc_stub_impl(_ctx):
    return [CcInfo()]

_cc_stub = rule(implementation = _cc_stub_impl)

def _ctx_with_imports(imports, deps = []):
    return struct(
        attr = struct(
            deps = deps,
            imports = imports,
        ),
        build_file_path = "foo/bar/BUILD.bazel",
        workspace_name = "rules_py",
        # Under bzlmod we have to set the workspace name otherwise we get _main
        label = Label("@@rules_py//foo/bar:baz"),
    )

def _can_resolve_path_in_workspace_test_impl(ctx):
    env = unittest.begin(ctx)

    # The import path is the current package
    fake_ctx = _ctx_with_imports(["."])
    imports = py_library.make_imports_depset(fake_ctx).to_list()
    asserts.equals(env, "rules_py/foo/bar", imports[0])

    # Empty string import is semantically equal to "."
    fake_ctx = _ctx_with_imports([""])
    imports = py_library.make_imports_depset(fake_ctx).to_list()
    asserts.equals(env, "rules_py/foo/bar", imports[0])

    # Empty imports array results in just the workspace root import
    fake_ctx = _ctx_with_imports([])
    imports = py_library.make_imports_depset(fake_ctx).to_list()
    asserts.equals(env, 1, len(imports))
    asserts.equals(env, "rules_py", imports[0])

    # The import path is the parent package
    fake_ctx = _ctx_with_imports([".."])
    imports = py_library.make_imports_depset(fake_ctx).to_list()
    asserts.equals(env, "rules_py/foo", imports[0])

    # The import path is both the current and parent package
    fake_ctx = _ctx_with_imports([".", ".."])
    imports = py_library.make_imports_depset(fake_ctx).to_list()
    asserts.equals(env, "rules_py/foo/bar", imports[0])
    asserts.equals(env, "rules_py/foo", imports[1])

    # The import path is the current package, but with trailing /
    fake_ctx = _ctx_with_imports(["./"])
    imports = py_library.make_imports_depset(fake_ctx).to_list()
    asserts.equals(env, "rules_py/foo/bar", imports[0])

    # The import path has some other child path in it
    fake_ctx = _ctx_with_imports(["./baz"])
    imports = py_library.make_imports_depset(fake_ctx).to_list()
    asserts.equals(env, "rules_py/foo/bar/baz", imports[0])

    # The import path is at the root
    fake_ctx = _ctx_with_imports(["../.."])
    imports = py_library.make_imports_depset(fake_ctx).to_list()
    asserts.equals(env, "rules_py", imports[0])

    # The relative import path is longer than the path from the root
    fake_ctx = _ctx_with_imports(["../some/python/library/imp/path"])
    imports = py_library.make_imports_depset(fake_ctx).to_list()
    asserts.equals(env, "rules_py/foo/some/python/library/imp/path", imports[0])

    # Transitive imports are included in depset
    fake_ctx = _ctx_with_imports([".."], [ctx.attr.import_dep])
    imports = py_library.make_imports_depset(fake_ctx).to_list()

    # Note that under bzlmod the import_dep's repo is _main.
    # We can't override or force this because we're using a real label below.
    asserts.equals(env, "{}/py/tests/import-pathing/baz".format(ctx.workspace_name), imports[0])

    # The dep is a rules_py py_library, which appends the workspace root to its
    # own imports, so that entry is carried transitively too.
    asserts.equals(env, ctx.workspace_name, imports[1])
    asserts.equals(env, "rules_py/foo", imports[2])

    return unittest.end(env)

_can_resolve_path_in_workspace_test = unittest.make(
    _can_resolve_path_in_workspace_test_impl,
    attrs = {
        "import_dep": attr.label(
            default = "@//py/tests/import-pathing:__import_list_for_test",
        ),
    },
)

def _external_repo_root_requires_files_test_impl(ctx):
    env = unittest.begin(ctx)

    def external_ctx(srcs = [], data = [], deps = [], label = Label("@@other_repo//foo:bar")):
        return struct(
            attr = struct(deps = deps, imports = [], srcs = srcs, data = data),
            workspace_name = "_main",
            label = label,
        )

    # A library without srcs or data puts no files at its repo root, and
    # Python 3.15 reports every `.pth` path that does not exist.
    imports = py_library.make_imports_depset(external_ctx()).to_list()
    asserts.equals(env, ["_main"], imports)

    imports = py_library.make_imports_depset(external_ctx(srcs = ["bar.py"])).to_list()
    asserts.equals(env, ["_main", "other_repo"], imports)

    # Data can hold an importable file, such as a prebuilt extension module.
    imports = py_library.make_imports_depset(external_ctx(data = ["_bar.so"])).to_list()
    asserts.equals(env, ["_main", "other_repo"], imports)

    # A rules_py dep carries its own repo root in PyInfo.imports, so an empty
    # wrapper over rules_py deps still drops its own repo root.
    imports = py_library.make_imports_depset(external_ctx(deps = [ctx.attr.rules_py_dep])).to_list()
    asserts.equals(env, ["_main"], imports)

    # Deps without rules_py's PyInfo (@rules_python or CcInfo targets) do not
    # add their repo root to `imports`, so a wrapper over them from the same
    # repo must keep it.
    same_repo = ctx.attr.same_repo_dep.label
    imports = py_library.make_imports_depset(external_ctx(
        deps = [ctx.attr.same_repo_dep],
        label = same_repo.same_package_label("bar"),
    )).to_list()
    asserts.equals(env, ["_main", same_repo.repo_name], imports)

    # The root of a wrapper's own repo does not help a dep from another repo.
    imports = py_library.make_imports_depset(external_ctx(deps = [ctx.attr.rules_python_dep])).to_list()
    asserts.equals(env, ["_main"], imports)

    imports = py_library.make_imports_depset(external_ctx(deps = [ctx.attr.cc_dep])).to_list()
    asserts.equals(env, ["_main"], imports)

    return unittest.end(env)

_external_repo_root_requires_files_test = unittest.make(
    _external_repo_root_requires_files_test_impl,
    attrs = {
        "cc_dep": attr.label(
            default = "@//py/tests/import-pathing:__cc_dep_for_test",
        ),
        "rules_py_dep": attr.label(
            default = "@//py/tests/import-pathing:__empty_rules_py_dep_for_test",
        ),
        "rules_python_dep": attr.label(
            default = "@//py/tests/import-pathing:__rules_python_dep_for_test",
        ),
        "same_repo_dep": attr.label(
            default = "@rules_python//python:defs_bzl",
        ),
    },
)

def _fails_on_imp_path_that_breaks_workspace_root_imp(ctx):
    env = analysistest.begin(ctx)
    asserts.expect_failure(env, "Import paths must not escape the workspace root")
    return analysistest.end(env)

_fails_on_imp_path_that_breaks_workspace_root_test = analysistest.make(
    _fails_on_imp_path_that_breaks_workspace_root_imp,
    expect_failure = True,
)

def _fails_on_absolute_imp_impl(ctx):
    env = analysistest.begin(ctx)
    asserts.expect_failure(env, "Absolute paths are not supported")
    return analysistest.end(env)

_fails_on_absolute_imp_test = analysistest.make(
    _fails_on_absolute_imp_impl,
    expect_failure = True,
)

# buildifier: disable=function-docstring
# buildifier: disable=unnamed-macro
def py_library_import_pathing_test_suite():
    _py_library(
        name = "__empty_rules_py_dep_for_test",
        tags = ["manual"],
    )

    _rules_python_stub(
        name = "__rules_python_dep_for_test",
        tags = ["manual"],
    )

    _cc_stub(
        name = "__cc_dep_for_test",
        tags = ["manual"],
    )

    unittest.suite(
        "py_library_import_pathing_test_suite",
        _can_resolve_path_in_workspace_test,
        _external_repo_root_requires_files_test,
    )

    _py_library(
        name = "__imports_break_out_of_root_lib",
        imports = ["../../../.."],
        tags = ["manual"],
    )

    _fails_on_imp_path_that_breaks_workspace_root_test(
        name = "imp_path_that_breaks_workspace_root",
        target_under_test = ":__imports_break_out_of_root_lib",
    )

    _py_library(
        name = "__imp_path_is_absolute_lib",
        imports = ["/foo"],
        tags = ["manual"],
    )

    _fails_on_absolute_imp_test(
        name = "imp_path_can_not_be_absolute",
        target_under_test = ":__imp_path_is_absolute_lib",
    )
