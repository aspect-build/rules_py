"""Rule that turns a dep_group no hub defines into an analysis error."""

load("@bazel_skylib//rules:common_settings.bzl", "BuildSettingInfo")

def _unknown_dep_group_impl(ctx):
    group = ctx.attr._dep_group[BuildSettingInfo].value

    # The dep_group flag is global across hubs, so a group another hub defines
    # leaves this hub's targets incompatible rather than failing.
    if group and group not in ctx.attr.all_groups:
        fail(("dep_group {group} is not defined by any hub; @{hub} defines: {groups}; all hubs define: {all_groups}. " +
              "Fix the dep_group attribute on the consuming target, or a --@<hub>//dep_group flag, including one in .bazelrc.").format(
            group = repr(group),
            hub = ctx.attr.hub_name,
            groups = ", ".join(sorted(ctx.attr.groups)),
            all_groups = ", ".join(ctx.attr.all_groups),
        ))
    return [DefaultInfo(), ctx.attr._incompatible[platform_common.ConstraintValueInfo]]

unknown_dep_group = rule(
    doc = "Resolves to `@platforms//:incompatible` unless no hub defines the active dep_group, which fails analysis.",
    implementation = _unknown_dep_group_impl,
    attrs = {
        "all_groups": attr.string_list(mandatory = True, doc = "The dep_groups defined by every hub."),
        "groups": attr.string_list(mandatory = True, doc = "The dep_groups defined by this hub."),
        "hub_name": attr.string(mandatory = True, doc = "The hub's apparent name, for the error message."),
        "_dep_group": attr.label(default = "//uv/private/constraints/dep_group:dep_group"),
        "_incompatible": attr.label(default = "@platforms//:incompatible"),
    },
)
