"""Test helpers for provider-based wheel leaves and forwarding wrappers in py_image_layer."""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")
load("//py:defs.bzl", "PyInfo")
load("//py/private:import_dirs_info.bzl", "ImportDirsInfo")
load("//py/private:providers.bzl", "PyWheelsInfo", "make_wheel_record")
load("//py/private/toolchain:types.bzl", "PY_TOOLCHAIN")

def _custom_wheel_leaf_impl(ctx):
    py_runtime = ctx.toolchains[PY_TOOLCHAIN].py3_runtime
    major = py_runtime.interpreter_version_info.major
    minor = py_runtime.interpreter_version_info.minor
    install_tree = ctx.actions.declare_directory(ctx.label.name + ".install")
    pkg = ctx.attr.package_name

    ctx.actions.run_shell(
        outputs = [install_tree],
        command = """
set -eu
site="$1/lib/python$2.$3/site-packages"
mkdir -p "$site/$4" "$site/$4-1.0.dist-info"
printf 'NAME = "%s"\n' "$4" > "$site/$4/__init__.py"
printf 'Metadata-Version: 2.1\nName: %s\nVersion: 1.0\n' "$4" > "$site/$4-1.0.dist-info/METADATA"
""",
        arguments = [install_tree.path, str(major), str(minor), pkg],
    )

    rf_parts = [
        s
        for s in [ctx.label.repo_name or ctx.workspace_name, ctx.label.package, install_tree.basename]
        if s
    ]
    site_rfpath = "/".join(rf_parts) + "/lib/python{}.{}/site-packages".format(major, minor)
    dist_info = "{}-1.0.dist-info".format(pkg)
    record = make_wheel_record(
        site_packages_rfpath = site_rfpath,
        install_tree = install_tree,
        package_name = pkg,
        top_levels = (pkg, dist_info),
        top_level_dirs = (pkg,),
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
            own_wheel = record,
        ),
        ImportDirsInfo(
            import_dirs = depset(
                [install_tree.path + "/lib/python{}.{}/site-packages".format(major, minor)],
                transitive = dep_import_dirs,
            ),
            pyi_import_dirs = depset(),
        ),
    ]

custom_wheel_leaf = rule(
    implementation = _custom_wheel_leaf_impl,
    attrs = {
        "deps": attr.label_list(),
        "package_name": attr.string(mandatory = True),
    },
    toolchains = [PY_TOOLCHAIN],
)

def _opt_transition_impl(_settings, _attr):
    return {"//command_line_option:compilation_mode": "opt"}

_opt_transition = transition(
    implementation = _opt_transition_impl,
    inputs = [],
    outputs = ["//command_line_option:compilation_mode"],
)

def _forwarding_wrapper_impl(ctx):
    actual = ctx.attr.actual[0] if type(ctx.attr.actual) == "list" else ctx.attr.actual
    return [
        DefaultInfo(
            files = actual[DefaultInfo].files,
            runfiles = actual[DefaultInfo].default_runfiles,
        ),
        actual[PyInfo],
        # Strip `own_wheel` so only the underlying leaf is recognized as a wheel leaf.
        PyWheelsInfo(wheels = actual[PyWheelsInfo].wheels),
        actual[ImportDirsInfo],
    ]

forwarding_wrapper = rule(
    implementation = _forwarding_wrapper_impl,
    attrs = {
        "actual": attr.label(
            mandatory = True,
            providers = [PyInfo, PyWheelsInfo, ImportDirsInfo],
        ),
    },
)

transitioning_forwarding_wrapper = rule(
    implementation = _forwarding_wrapper_impl,
    attrs = {
        "actual": attr.label(
            cfg = _opt_transition,
            mandatory = True,
            providers = [PyInfo, PyWheelsInfo, ImportDirsInfo],
        ),
    },
)

def _string_actual_library_impl(ctx):
    out = ctx.actions.declare_file(ctx.attr.name + "_mod.py")
    ctx.actions.write(out, 'VALUE = "{}"\n'.format(ctx.attr.actual))
    return [
        DefaultInfo(
            files = depset([out]),
            runfiles = ctx.runfiles(files = [out]),
        ),
        PyInfo(
            imports = depset(),
            transitive_pyi_files = depset(),
            transitive_sources = depset([out]),
            virtual_dependencies = depset(),
            virtual_resolutions = depset(),
        ),
        ImportDirsInfo(
            import_dirs = depset(),
            pyi_import_dirs = depset(),
        ),
    ]

string_actual_library = rule(
    implementation = _string_actual_library_impl,
    attrs = {
        "actual": attr.string(mandatory = True),
    },
)

def _wheel_without_install_tree_impl(ctx):
    _ = ctx
    record = make_wheel_record(
        site_packages_rfpath = "_main/missing/lib/python3.13/site-packages",
        package_name = "missing_tree",
    )
    return [
        DefaultInfo(files = depset()),
        PyInfo(
            imports = depset(),
            transitive_pyi_files = depset(),
            transitive_sources = depset(),
            virtual_dependencies = depset(),
            virtual_resolutions = depset(),
        ),
        PyWheelsInfo(
            wheels = depset([record]),
            own_wheel = record,
        ),
        ImportDirsInfo(
            import_dirs = depset(),
            pyi_import_dirs = depset(),
        ),
    ]

wheel_without_install_tree = rule(
    implementation = _wheel_without_install_tree_impl,
)

def _source_layer_inputs_test_impl(ctx):
    env = analysistest.begin(ctx)
    default_actions = [
        a
        for a in analysistest.target_actions(env)
        if a.mnemonic == "PyImageLayer" and
           any([f.basename.endswith("_default.tar.gz") for f in a.outputs.to_list()])
    ]
    asserts.equals(env, 1, len(default_actions), "expected one default source layer tar action")
    if default_actions:
        leaked = [
            f.path
            for f in default_actions[0].inputs.to_list()
            if f.basename.endswith(".install")
        ]
        asserts.equals(
            env,
            [],
            leaked,
            "wheel install trees must not become inputs to the default source layer action",
        )
    return analysistest.end(env)

source_layer_inputs_test = analysistest.make(_source_layer_inputs_test_impl)
