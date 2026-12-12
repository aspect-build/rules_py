"""Analysis tests for virtual_deps resolution filtering."""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")
load("//py/private:providers.bzl", "PyWheelsInfo")
load("//py/private:py_info.bzl", "PyInfo")

def _has(values, fragment):
    return any([fragment in value for value in values])

def _resolution_closure_test_impl(ctx):
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)

    runfiles = [f.short_path for f in target[DefaultInfo].default_runfiles.files.to_list()]
    sources = [f.short_path for f in target[PyInfo].transitive_sources.to_list()] if PyInfo in target else []
    imports = target[PyInfo].imports.to_list() if PyInfo in target else []
    wheels = [w.site_packages_rfpath for w in target[PyWheelsInfo].wheels.to_list()] if PyWheelsInfo in target else []

    for fragment in ctx.attr.expected_in_runfiles:
        asserts.true(env, _has(runfiles, fragment), "{} missing from runfiles".format(fragment))
    for fragment in ctx.attr.forbidden:
        asserts.false(env, _has(runfiles, fragment), "{} leaked into runfiles".format(fragment))
        asserts.false(env, _has(sources, fragment), "{} leaked into transitive_sources".format(fragment))
        asserts.false(env, _has(imports, fragment), "{} leaked into imports".format(fragment))
        asserts.false(env, _has(wheels, fragment), "{} leaked into PyWheelsInfo".format(fragment))

    return analysistest.end(env)

resolution_closure_test = analysistest.make(
    _resolution_closure_test_impl,
    attrs = {
        "expected_in_runfiles": attr.string_list(),
        "forbidden": attr.string_list(),
    },
)

def _image_layer_closure_test_impl(ctx):
    env = analysistest.begin(ctx)
    actions = analysistest.target_actions(env)
    input_paths = [
        f.short_path
        for action in actions
        for f in action.inputs.to_list()
    ]

    for fragment in ctx.attr.expected:
        asserts.true(env, _has(input_paths, fragment), "{} missing from image layer inputs".format(fragment))
    for fragment in ctx.attr.forbidden:
        asserts.false(env, _has(input_paths, fragment), "{} leaked into image layer inputs".format(fragment))

    return analysistest.end(env)

image_layer_closure_test = analysistest.make(
    _image_layer_closure_test_impl,
    attrs = {
        "expected": attr.string_list(),
        "forbidden": attr.string_list(),
    },
)

def _pex_closure_test_impl(ctx):
    env = analysistest.begin(ctx)
    pex_actions = [a for a in analysistest.target_actions(env) if a.mnemonic == "PyPex"]
    asserts.equals(env, 1, len(pex_actions), "expected one PyPex action")
    input_paths = [f.short_path for f in pex_actions[0].inputs.to_list()]

    for fragment in ctx.attr.expected:
        asserts.true(env, _has(input_paths, fragment), "{} missing from PyPex inputs".format(fragment))
    for fragment in ctx.attr.forbidden:
        asserts.false(env, _has(input_paths, fragment), "{} leaked into PyPex inputs".format(fragment))

    return analysistest.end(env)

pex_closure_test = analysistest.make(
    _pex_closure_test_impl,
    attrs = {
        "expected": attr.string_list(),
        "forbidden": attr.string_list(),
    },
)
