"""Analysis test for a library whose rule keeps a `data` attribute `py_image_layer` is not meant to read."""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")
load("//py:defs.bzl", "PyInfo")

def _annotated_lib_impl(ctx):
    return [
        DefaultInfo(
            files = depset(ctx.files.srcs),
            default_runfiles = ctx.runfiles(files = ctx.files.srcs),
        ),
        PyInfo(
            imports = depset(),
            transitive_pyi_files = depset(),
            transitive_sources = depset(ctx.files.srcs),
            virtual_dependencies = depset(),
            virtual_resolutions = depset(),
        ),
    ]

annotated_lib = rule(
    implementation = _annotated_lib_impl,
    attrs = {
        "srcs": attr.label_list(allow_files = [".py"]),
        "data": attr.string_dict(),
    },
)

def _annotated_lib_impl_test(ctx):
    env = analysistest.begin(ctx)
    for action in analysistest.target_actions(env):
        if any(["_default." in out.basename for out in action.outputs.to_list()]):
            inputs = [f.basename for f in action.inputs.to_list()]
            asserts.true(env, "annotated.py" in inputs, "the library's own source is an input of the source layer")
    return analysistest.end(env)

annotated_lib_test = analysistest.make(_annotated_lib_impl_test)
