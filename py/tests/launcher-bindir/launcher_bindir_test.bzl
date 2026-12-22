"""Analysis tests: a launcher that pins no interpreter stays in its caller's configuration."""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")

_OutputRootsInfo = provider(
    doc = "Output roots of a launcher and of a plain file built in the same configuration.",
    fields = {
        "launcher_root": "root path of the launcher's executable",
        "reference_root": "root path of a file from a non-Python rule",
    },
)

def _output_roots_probe_impl(ctx):
    return [_OutputRootsInfo(
        launcher_root = ctx.attr.launcher[DefaultInfo].files_to_run.executable.root.path,
        reference_root = ctx.file.reference.root.path,
    )]

output_roots_probe = rule(
    implementation = _output_roots_probe_impl,
    attrs = {
        "launcher": attr.label(executable = True, cfg = "target", mandatory = True),
        "reference": attr.label(allow_single_file = True, mandatory = True),
    },
)

def _launcher_bindir_test_impl(ctx):
    env = analysistest.begin(ctx)
    info = analysistest.target_under_test(env)[_OutputRootsInfo]
    asserts.equals(env, info.reference_root, info.launcher_root)
    return analysistest.end(env)

launcher_bindir_test = analysistest.make(
    _launcher_bindir_test_impl,
    config_settings = {
        str(Label("//py:python_version")): "3.13",
    },
)

freethreaded_launcher_bindir_test = analysistest.make(
    _launcher_bindir_test_impl,
    config_settings = {
        str(Label("//py:freethreaded")): True,
        str(Label("//py:python_version")): "3.13",
    },
)
