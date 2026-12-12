"""Custom wheel rule using only public symbols from //py:defs.bzl."""

load(
    "//py:defs.bzl",
    "ImportDirsInfo",
    "PyInfo",
    "PyWheelsInfo",
    "make_wheel_record",
)

def _custom_wheel_impl(ctx):
    install_tree = ctx.actions.declare_directory(ctx.label.name + ".install")
    site_subdir = ctx.attr.site_packages_subdir
    data_subdir = ctx.attr.data_subdir

    if ctx.attr.role == "core":
        command = """
set -eu
site="$1${2:+/$2}"
data="$1${3:+/$3}"
mkdir -p "$site/shared_pkg" "$site/custom_core-1.0.dist-info" "$data/share/custom_core"
cat > "$site/shared_pkg/__init__.py" <<'EOF'
def core_val() -> int:
    return 10

def main() -> None:
    print("cli-ok")
EOF
: > "$site/shared_pkg/py.typed"
cat > "$site/custom_core-1.0.dist-info/METADATA" <<'EOF'
Metadata-Version: 2.1
Name: custom-core
Version: 1.0
EOF
printf 'hello-custom-data\n' > "$data/share/custom_core/greeting.txt"
"""
        top_levels = ("shared_pkg", "custom_core-1.0.dist-info")
        top_level_dirs = ("shared_pkg",)
        regular_roots = ("shared_pkg",)
        console_scripts = ("custom-cli=shared_pkg:main",)
        data_files = ("share/custom_core/greeting.txt",)
    else:
        command = """
set -eu
site="$1${2:+/$2}"
mkdir -p "$site/shared_pkg" "$site/custom_ext-1.0.dist-info"
cat > "$site/shared_pkg/ext.py" <<'EOF'
def ext_val() -> int:
    return 32
EOF
cat > "$site/custom_ext-1.0.dist-info/METADATA" <<'EOF'
Metadata-Version: 2.1
Name: custom-ext
Version: 1.0
EOF
"""
        top_levels = ("shared_pkg", "custom_ext-1.0.dist-info")
        top_level_dirs = ("shared_pkg",)
        regular_roots = ()
        console_scripts = ()
        data_files = ()

    ctx.actions.run_shell(
        outputs = [install_tree],
        command = command,
        arguments = [install_tree.path, site_subdir, data_subdir],
    )

    rf_parts = [
        s
        for s in [ctx.label.repo_name or ctx.workspace_name, ctx.label.package, install_tree.basename]
        if s
    ]
    site_rfpath = "/".join(rf_parts + ([site_subdir] if site_subdir else []))
    import_dir = install_tree.path + ("/" + site_subdir if site_subdir else "")

    record = make_wheel_record(
        site_packages_rfpath = site_rfpath,
        site_packages_subdir = site_subdir,
        data_subdir = data_subdir,
        install_tree = install_tree,
        top_levels = top_levels,
        top_level_dirs = top_level_dirs,
        namespace_top_levels = ("shared_pkg",) if ctx.attr.role != "core" else (),
        namespace_entries = ("shared_pkg/ext.py",) if ctx.attr.role != "core" else (),
        namespace_dirs = ("shared_pkg",) if ctx.attr.role != "core" else (),
        regular_roots = regular_roots,
        console_scripts = console_scripts,
        data_files = data_files,
    )

    dep_wheels = [d[PyWheelsInfo].wheels for d in ctx.attr.deps if PyWheelsInfo in d]
    dep_imports = [d[PyInfo].imports for d in ctx.attr.deps if PyInfo in d]
    dep_sources = [d[PyInfo].transitive_sources for d in ctx.attr.deps if PyInfo in d]
    dep_import_dirs = [d[ImportDirsInfo].import_dirs for d in ctx.attr.deps if ImportDirsInfo in d]

    return [
        DefaultInfo(
            files = depset([install_tree]),
            runfiles = ctx.runfiles(files = [install_tree]).merge_all([
                d[DefaultInfo].default_runfiles
                for d in ctx.attr.deps
            ]),
        ),
        PyInfo(
            imports = depset([site_rfpath], transitive = dep_imports),
            transitive_pyi_files = depset(),
            transitive_sources = depset([install_tree], transitive = dep_sources),
            virtual_dependencies = depset(),
            virtual_resolutions = depset(),
        ),
        PyWheelsInfo(
            wheels = depset([record], transitive = dep_wheels, order = "postorder"),
        ),
        ImportDirsInfo(
            import_dirs = depset([import_dir], transitive = dep_import_dirs),
            pyi_import_dirs = depset(),
        ),
    ]

custom_wheel = rule(
    implementation = _custom_wheel_impl,
    attrs = {
        "data_subdir": attr.string(default = "data"),
        "deps": attr.label_list(),
        "role": attr.string(default = "core", values = ["core", "ext"]),
        "site_packages_subdir": attr.string(default = "site-packages"),
    },
)
