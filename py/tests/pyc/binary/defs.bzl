"""Lists a binary's runfiles under a given `--@rules_py//py:precompile`."""

def _precompile_transition_impl(_settings, attr):
    return {"//py:precompile": attr.precompile_flag}

_precompile_transition = transition(
    implementation = _precompile_transition_impl,
    inputs = [],
    outputs = ["//py:precompile"],
)

def _runfiles_manifest_impl(ctx):
    binary = ctx.attr.binary[0]
    manifest = ctx.actions.declare_file(ctx.label.name + ".txt")
    ctx.actions.write(manifest, "\n".join(sorted([
        f.short_path
        for f in binary[DefaultInfo].default_runfiles.files.to_list()
    ])) + "\n")
    return DefaultInfo(files = depset([manifest]))

runfiles_manifest = rule(
    implementation = _runfiles_manifest_impl,
    attrs = {
        "binary": attr.label(cfg = _precompile_transition, mandatory = True),
        "precompile_flag": attr.string(mandatory = True),
    },
)

def _exec_runfiles_manifest_impl(ctx):
    manifest = ctx.actions.declare_file(ctx.label.name + ".txt")
    ctx.actions.write(manifest, "\n".join(sorted([
        f.short_path
        for f in ctx.attr.binary[DefaultInfo].default_runfiles.files.to_list()
    ])) + "\n")
    return DefaultInfo(files = depset([manifest]))

exec_runfiles_manifest = rule(
    doc = "Lists the runfiles of an exec-configured binary under a given `--@rules_py//py:precompile`.",
    implementation = _exec_runfiles_manifest_impl,
    cfg = _precompile_transition,
    attrs = {
        "binary": attr.label(cfg = "exec", executable = True, mandatory = True),
        "precompile_flag": attr.string(mandatory = True),
    },
)
