"""Root-module configuration independent of interpreter provisioning.

See docs/python-version-project-scope.md for setup and ownership requirements.
"""

# Lets bzl_library targets that load config.bzl depend on it.
_CONFIG_BUILD = """\
load("@bazel_lib//:bzl_library.bzl", "bzl_library")

exports_files(["config.bzl"])

bzl_library(
    name = "config",
    srcs = ["config.bzl"],
    visibility = ["//visibility:public"],
)
"""

# Aliased by //py/private/interpreter under project scope; see version_flags.bzl.
_PROJECT_FLAGS_LOAD = 'load("@bazel_skylib//rules:common_settings.bzl", "string_flag")\n'

_PROJECT_FLAGS_BUILD = """\
string_flag(
    name = "python_version",
    build_setting_default = "",
    scope = "project",
    visibility = ["//visibility:public"],
)

[
    string_flag(
        name = name,
        build_setting_default = "<unset>",
        scope = "project",
        visibility = ["@rules_py//py:__subpackages__"],
    )
    for name in ["baseline_python_version", "baseline_rules_python_version"]
]
"""

def _parse_bazel_major_minor(bazel_version):
    parts = bazel_version.split(".")
    if len(parts) < 2:
        return None
    major_str = parts[0].split("-")[0]
    minor_str = parts[1].split("-")[0]
    if not major_str.isdigit() or not minor_str.isdigit():
        return None
    return (int(major_str), int(minor_str))

def _config_repo_impl(rctx):
    if rctx.attr.python_version_scope == "project" and native.bazel_version:
        parsed = _parse_bazel_major_minor(native.bazel_version)
        if parsed != None and parsed < (9, 2):
            fail("Python version project scope requires Bazel 9.2 or later")
    build = _CONFIG_BUILD
    if rctx.attr.python_version_scope == "project":
        build = _PROJECT_FLAGS_LOAD + _CONFIG_BUILD + "\n" + _PROJECT_FLAGS_BUILD
        rctx.file("PROJECT.scl", 'project = {"actual": "//:PROJECT.scl"}\n')
    rctx.file("BUILD.bazel", build)
    rctx.file("config.bzl", "PYTHON_VERSION_SCOPE = %r\n" % rctx.attr.python_version_scope)
    return rctx.repo_metadata(reproducible = True)

_config_repo = repository_rule(
    implementation = _config_repo_impl,
    attrs = {"python_version_scope": attr.string()},
)

def _config_impl(module_ctx):
    scope = ""
    configured = False
    for mod in module_ctx.modules:
        for tag in mod.tags.python_version_scope:
            if not mod.is_root:
                continue
            if configured:
                fail("python_version_scope may only be configured once")
            configured = True
            scope = tag.scope
    _config_repo(name = "rules_py_config", python_version_scope = scope)
    return module_ctx.extension_metadata(reproducible = True)

python_config = module_extension(
    doc = """Global configuration for rules_py, independent of interpreter provisioning.

Experimental: Python version project scoping relies on Bazel 9.2+ project
scoping (`PROJECT.scl`, `scope = "project"`) and may change or be removed
outside semver if Bazel's project scoping changes.

Only the root module may opt into Python version project scoping; dependency
module tags are ignored. The root
`//:PROJECT.scl` defines which targets retain version transitions. Unowned targets
reset to the invocation's baseline. Omitting the tag preserves existing behavior.
""",
    implementation = _config_impl,
    tag_classes = {
        "python_version_scope": tag_class(
            doc = """Experimental: configure whether `@rules_py//py:python_version` uses `"universal"` or `"project"` scope.

Relies on Bazel 9.2+ project scoping (`PROJECT.scl`, `scope = "project"`) and
may change or be removed outside semver if Bazel's project scoping changes.
""",
            attrs = {
                "scope": attr.string(mandatory = True, values = ["universal", "project"]),
            },
        ),
    },
)
