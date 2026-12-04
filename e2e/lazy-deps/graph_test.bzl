"""Checks the PyLazyGraphInfo of a `.lazy` node."""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")
load("@rules_py//py/private:lazy_graph.bzl", "PyLazyGraphInfo", "dormant_label")

def _labels(dormant):
    return sorted([str(dormant_label(dep)) for dep in dormant.to_list()])

def _expected(ctx, labels):
    return sorted([str(ctx.label.same_package_label(label.lstrip(":"))) for label in labels])

def _lazy_graph_test_impl(ctx):
    env = analysistest.begin(ctx)
    info = analysistest.target_under_test(env)[PyLazyGraphInfo]
    asserts.equals(env, _expected(ctx, ctx.attr.lazy), _labels(info.lazy))
    asserts.equals(env, _expected(ctx, ctx.attr.types), _labels(info.types))
    return analysistest.end(env)

lazy_graph_test = analysistest.make(
    _lazy_graph_test_impl,
    attrs = {
        "lazy": attr.string_list(doc = "Labels, relative to this package, the node needs at run time."),
        "types": attr.string_list(doc = "Labels, relative to this package, the node needs for type checking."),
    },
)
