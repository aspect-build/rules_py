"""A wheel rule written outside rules_py, on top of its public wheel contract."""

load("@rules_py//py:defs.bzl", "ImportDirsInfo", "PyInfo", "PyWheelsInfo", "py_wheel_record")

_WRITE_TREE = """
set -eu
tree="$1"; shift
while [ "$#" -gt 0 ]; do
    mkdir -p "$(dirname "$tree/$1")"
    printf '%s' "$2" > "$tree/$1"
    shift 2
done
"""

def _tree_wheel_impl(ctx):
    install_tree = ctx.actions.declare_directory(ctx.label.name + ".tree")
    arguments = ctx.actions.args()
    arguments.add(install_tree.path)
    for base, files in ((ctx.attr.site_packages_subdir, ctx.attr.sources), (ctx.attr.data_subdir, ctx.attr.data)):
        for path, content in files.items():
            arguments.add_all([base + "/" + path if base else path, content])
    ctx.actions.run_shell(
        outputs = [install_tree],
        command = _WRITE_TREE,
        arguments = [arguments],
    )

    wheel = py_wheel_record(
        install_tree = install_tree,
        package_name = ctx.attr.package_name,
        site_packages_subdir = ctx.attr.site_packages_subdir,
        record_paths = ctx.attr.sources.keys(),
        data_subdir = ctx.attr.data_subdir,
        data_files = ctx.attr.data.keys(),
        console_scripts = ctx.attr.console_scripts,
    )
    return [
        DefaultInfo(
            files = depset([install_tree]),
            default_runfiles = ctx.runfiles(files = [install_tree]),
        ),
        PyInfo(
            imports = depset([wheel.site_packages_rfpath]),
            transitive_pyi_files = depset(),
            transitive_sources = depset([install_tree]),
            virtual_dependencies = depset(),
            virtual_resolutions = depset(),
        ),
        ImportDirsInfo(
            import_dirs = depset(["/".join([part for part in [install_tree.path, ctx.attr.site_packages_subdir] if part])]),
            pyi_import_dirs = depset(),
        ),
        PyWheelsInfo(wheels = depset([wheel])),
    ]

tree_wheel = rule(
    implementation = _tree_wheel_impl,
    doc = "Installs a wheel whose files an action writes, the way a wheel built from source is, and describes it to rules_py with `py_wheel_record`.",
    attrs = {
        "sources": attr.string_dict(
            mandatory = True,
            doc = "Content of the wheel, by path relative to `site_packages_subdir`.",
        ),
        "data": attr.string_dict(
            doc = "Content of the wheel's `.data/data/` files, by path relative to `data_subdir`.",
        ),
        "package_name": attr.string(mandatory = True),
        "site_packages_subdir": attr.string(mandatory = True),
        "data_subdir": attr.string(),
        "console_scripts": attr.string_list(),
    },
)
