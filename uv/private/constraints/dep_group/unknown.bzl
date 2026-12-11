"""Rule that turns a dep_group missing from a hub into an analysis error."""

load("@bazel_skylib//rules:common_settings.bzl", "BuildSettingInfo")

def _unknown_dep_group_impl(ctx):
    group = ctx.attr._dep_group[BuildSettingInfo].value
    if group and group not in ctx.attr.groups:
        fail("dep_group {group} is not defined in the hub @{hub}; its dep_groups are: {groups}. Set dep_group on the consuming target to one of them.".format(
            group = repr(group),
            hub = ctx.label.workspace_name,
            groups = ", ".join(sorted(ctx.attr.groups)),
        ))
    return [DefaultInfo(), ctx.attr._incompatible[platform_common.ConstraintValueInfo]]

unknown_dep_group = rule(
    doc = "Resolves to `@platforms//:incompatible` unless the active dep_group is absent from the hub, which fails analysis.",
    implementation = _unknown_dep_group_impl,
    attrs = {
        "groups": attr.string_list(mandatory = True, doc = "The dep_groups defined by the hub."),
        "_dep_group": attr.label(default = "//uv/private/constraints/dep_group:dep_group"),
        "_incompatible": attr.label(default = "@platforms//:incompatible"),
    },
)
