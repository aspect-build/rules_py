"Module Extensions used from MODULE.bazel"

load("//py/private/interpreter:extension.bzl", _python_interpreters = "python_interpreters")
load("//py/private/toolchain:ty_versions.bzl", "DEFAULT_TY_VERSION")
load(":toolchains.bzl", "DEFAULT_TOOLS_REPOSITORY", "rules_py_toolchains")

python_interpreters = _python_interpreters

py_toolchain = tag_class(attrs = {
    "name": attr.string(doc = """\
Base name for generated repositories, allowing more than one toolchain to be registered.
Overriding the default is only permitted in the root module.
""", default = DEFAULT_TOOLS_REPOSITORY),
    "ty_version": attr.string(doc = """\
Version of ty backing the default type checker toolchain.
Only honored from the root module. Repositories registered by other modules always use DEFAULT_TY_VERSION.
""", default = DEFAULT_TY_VERSION),
})

def _toolchains_extension_impl(module_ctx):
    registrations = []
    root_name = None
    for mod in module_ctx.modules:
        for toolchain in mod.tags.rules_py_tools:
            if toolchain.name != DEFAULT_TOOLS_REPOSITORY and not mod.is_root:
                fail("""\
                Only the root module may override the default name for the rules_py_tools toolchain.
                This prevents conflicting registrations in the global namespace of external repos.
                """)

            # Ensure the root wins in case of differences
            if mod.is_root:
                rules_py_toolchains(toolchain.name, ty_version = toolchain.ty_version)
                root_name = toolchain.name
            else:
                registrations.append(toolchain)

    # Every module that depends on rules_py may register the default name, including rules_py itself, so create
    # each repository only once. Like interpreters.configure, ty_version is only honored from the root module, so
    # the result does not depend on the order of the non-root registrations.
    created = {root_name: True} if root_name else {}
    for toolchain in registrations:
        if toolchain.name not in created:
            rules_py_toolchains(toolchain.name, ty_version = DEFAULT_TY_VERSION)
            created[toolchain.name] = True

    return module_ctx.extension_metadata(reproducible = True)

py_tools = module_extension(
    implementation = _toolchains_extension_impl,
    tag_classes = {"rules_py_tools": py_toolchain},
)
