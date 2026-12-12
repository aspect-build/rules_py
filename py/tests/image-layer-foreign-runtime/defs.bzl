"""Fixtures and analysis tests for foreign RulesPythonPyInfo runtimes in py_image_layer."""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")
load("//py/private:py_info.bzl", "PyInfo")
load("//py/private:py_info_interop.bzl", "RulesPythonPyInfo")

def _opaque_compile_dep_impl(ctx):
    return [DefaultInfo(files = depset([ctx.file.artifact]))]

opaque_compile_dep = rule(
    doc = "Non-Python compile-time dep mimicking proto_library's descriptor set output.",
    implementation = _opaque_compile_dep_impl,
    attrs = {
        "artifact": attr.label(allow_single_file = True, mandatory = True),
    },
)

def _foreign_leaf_impl(ctx):
    generated = ctx.file.generated
    runtime = ctx.file.runtime
    sources = [generated, runtime] if ctx.attr.runtime_in_transitive_sources else [generated]
    return [
        DefaultInfo(
            files = depset([generated]),
            default_runfiles = ctx.runfiles(files = [generated, runtime]),
        ),
        RulesPythonPyInfo(
            transitive_sources = depset(sources),
            imports = depset(),
        ),
    ]

foreign_leaf = rule(
    doc = "RulesPythonPyInfo-only leaf with a hidden toolchain runtime and a non-Python compile dep.",
    implementation = _foreign_leaf_impl,
    attrs = {
        "generated": attr.label(allow_single_file = True, mandatory = True),
        "runtime": attr.label(allow_single_file = True, mandatory = True),
        "runtime_in_transitive_sources": attr.bool(mandatory = True),
        "deps": attr.label_list(),
    },
)

def _foreign_wrapper_over_wheel_impl(ctx):
    own = ctx.file.own
    wheel = ctx.attr.deps[0]
    return [
        DefaultInfo(
            files = depset([own]),
            default_runfiles = ctx.runfiles(files = [own]).merge(wheel[DefaultInfo].default_runfiles),
        ),
        RulesPythonPyInfo(
            transitive_sources = depset([own], transitive = [wheel[PyInfo].transitive_sources]),
            imports = wheel[PyInfo].imports,
        ),
    ]

foreign_wrapper_over_wheel = rule(
    doc = "RulesPythonPyInfo-only wrapper over a rules_py wheel dep.",
    implementation = _foreign_wrapper_over_wheel_impl,
    attrs = {
        "own": attr.label(allow_single_file = True, mandatory = True),
        "deps": attr.label_list(mandatory = True),
    },
)

def _no_wheel_in_default_layer_inputs_test_impl(ctx):
    env = analysistest.begin(ctx)
    default_actions = [
        action
        for action in analysistest.target_actions(env)
        if action.mnemonic == "PyImageLayer" and any([out.basename.endswith("_default.tar.gz") for out in action.outputs.to_list()])
    ]
    asserts.equals(env, 1, len(default_actions), "expected one default source-layer tar action")
    inputs = [f.path for f in default_actions[0].inputs.to_list()]
    asserts.true(
        env,
        any([p.endswith("/wrapper_own.py") for p in inputs]),
        "expected foreign wrapper's own source in default layer inputs",
    )
    asserts.equals(
        env,
        [],
        [p for p in inputs if ".install" in p or "whl_install__" in p],
        "wheel install trees must not enter default source layer action inputs",
    )
    return analysistest.end(env)

no_wheel_in_default_layer_inputs_test = analysistest.make(_no_wheel_in_default_layer_inputs_test_impl)
