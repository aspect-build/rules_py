"""Analysis tests for `py_wheel_record`."""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")
load("//py:defs.bzl", "py_wheel_record")
load("//py/private:providers.bzl", "make_wheel_record")

_RecordInfo = provider(
    doc = "The wheel record a probe built, for the tests to inspect.",
    fields = {"record": "The struct `py_wheel_record` or `make_wheel_record` returned."},
)

def _record_probe_impl(ctx):
    return [_RecordInfo(record = py_wheel_record(
        install_tree = ctx.file.install_tree,
        package_name = ctx.attr.package_name,
        site_packages_subdir = ctx.attr.site_packages_subdir,
        record_paths = ctx.attr.record_paths,
        data_subdir = ctx.attr.data_subdir,
        data_files = ctx.attr.data_files,
        console_scripts = ctx.attr.console_scripts,
    ))]

record_probe = rule(
    implementation = _record_probe_impl,
    doc = "Builds a wheel record from its attributes; tests read it through `_RecordInfo`.",
    attrs = {
        "install_tree": attr.label(
            allow_single_file = True,
            mandatory = True,
        ),
        "package_name": attr.string(mandatory = True),
        "site_packages_subdir": attr.string(mandatory = True),
        "record_paths": attr.string_list(),
        "data_subdir": attr.string(),
        "data_files": attr.string_list(),
        "console_scripts": attr.string_list(),
    },
)

def _guarded_record_probe_impl(ctx):
    return [_RecordInfo(record = make_wheel_record(
        site_packages_rfpath = ctx.attr.site_packages_rfpath,
        install_tree = ctx.file.install_tree,
        site_packages_subdir = ctx.attr.site_packages_subdir,
    ))]

guarded_record_probe = rule(
    implementation = _guarded_record_probe_impl,
    doc = "Builds a private wheel record whose path and subdirectory may disagree.",
    attrs = {
        "install_tree": attr.label(
            allow_single_file = True,
            mandatory = True,
        ),
        "site_packages_rfpath": attr.string(mandatory = True),
        "site_packages_subdir": attr.string(mandatory = True),
    },
)

_SITE_PACKAGES = "lib/python3.12/site-packages"

def _record(env):
    return analysistest.target_under_test(env)[_RecordInfo].record

def _record_test_impl(ctx):
    env = analysistest.begin(ctx)
    record = _record(env)

    asserts.equals(env, "zope-interface", record.package_name)
    asserts.equals(env, _SITE_PACKAGES, record.site_packages_subdir)
    asserts.equals(env, "", record.data_subdir)
    asserts.equals(env, "_main/py/tests/wheel-record/tree.txt/" + _SITE_PACKAGES, record.site_packages_rfpath)
    asserts.true(env, record.install_tree.short_path == "py/tests/wheel-record/tree.txt", record.install_tree.short_path)
    asserts.equals(env, ("demo", "demo-1.0.dist-info", "ns"), record.top_levels)
    asserts.equals(env, ("demo", "ns"), record.top_level_dirs)
    asserts.equals(env, ("ns",), record.namespace_top_levels)
    asserts.equals(env, ("ns/part",), record.namespace_entries)
    asserts.equals(env, (), record.namespace_dirs)
    asserts.equals(env, ("ns/part",), record.regular_roots)
    asserts.equals(env, ("demo-1.0.dist-info",), record.metadata_top_levels)
    asserts.equals(env, ["demo", "ns"], [tl for tl, _ in record.tl_claims])
    asserts.equals(env, (False, True, False, (), ()), (
        record.tl_claims[0][1].is_ns,
        record.tl_claims[0][1].is_dir,
        record.tl_claims[0][1].is_native,
        record.tl_claims[0][1].ns_entries,
        record.tl_claims[0][1].ns_dirs,
    ))
    asserts.equals(env, ("share/demo/data.json",), record.data_files)
    asserts.equals(env, ("demo=demo:main",), record.console_scripts)
    asserts.equals(env, "demo", record.cs_claims[0][0])
    asserts.equals(env, "demo", record.cs_claims[0][1].module)
    asserts.equals(env, "main", record.cs_claims[0][1].func)
    asserts.equals(env, record.site_packages_rfpath, record.cs_claims[0][1].site_packages)
    return analysistest.end(env)

record_test = analysistest.make(_record_test_impl)

def _record_at_tree_root_test_impl(ctx):
    env = analysistest.begin(ctx)
    record = _record(env)

    asserts.equals(env, "", record.site_packages_subdir)
    asserts.equals(env, "_main/py/tests/wheel-record/tree.txt", record.site_packages_rfpath)
    return analysistest.end(env)

record_at_tree_root_test = analysistest.make(_record_at_tree_root_test_impl)

def _record_in_another_repo_test_impl(ctx):
    env = analysistest.begin(ctx)
    record = _record(env)
    rfpath = record.site_packages_rfpath

    asserts.false(env, rfpath.startswith("_main/"), rfpath)
    asserts.false(env, rfpath.startswith("../"), rfpath)
    asserts.true(env, rfpath.endswith("/LICENSE/python"), rfpath)
    return analysistest.end(env)

record_in_another_repo_test = analysistest.make(_record_in_another_repo_test_impl)

def _record_with_escaping_paths_test_impl(ctx):
    env = analysistest.begin(ctx)
    record = _record(env)

    asserts.equals(env, ("demo",), record.top_levels)
    asserts.equals(env, (), record.metadata_top_levels)
    return analysistest.end(env)

record_with_escaping_paths_test = analysistest.make(_record_with_escaping_paths_test_impl)

def _record_with_data_subdir_test_impl(ctx):
    env = analysistest.begin(ctx)
    record = _record(env)

    asserts.equals(env, "prefix", record.data_subdir)
    return analysistest.end(env)

record_with_data_subdir_test = analysistest.make(_record_with_data_subdir_test_impl)
