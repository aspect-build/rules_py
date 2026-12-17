"""What an executable hands a type checker through PyInfo, and what it ships."""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")
load("@rules_py//py:defs.bzl", "PyInfo")

def _short_paths(files):
    return [f.short_path for f in files.to_list()]

def _type_deps_test_impl(ctx):
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    pyi = _short_paths(target[PyInfo].transitive_pyi_files)
    runfiles = _short_paths(target[DefaultInfo].default_runfiles.files)
    for path in ctx.attr.type_only:
        asserts.true(env, path in pyi, "{} missing from PyInfo.transitive_pyi_files: {}".format(path, pyi))
        asserts.false(env, path in runfiles, "{} shipped in runfiles".format(path))
    return analysistest.end(env)

type_deps_test = analysistest.make(
    _type_deps_test_impl,
    attrs = {
        "type_only": attr.string_list(doc = "Short paths reached only through type_deps."),
    },
)
