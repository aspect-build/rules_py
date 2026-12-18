"""Analysis tests for virtual_deps resolution filtering."""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")
load("//py/private:import_dirs_info.bzl", "ImportDirsInfo")
load("//py/private:providers.bzl", "PyWheelsInfo", "make_wheel_record")
load("//py/private:pth.bzl", "own_import_dirs")
load("//py/private:py_info.bzl", "PyInfo")
load("//py/private:py_library.bzl", "py_library_utils")
load("//py/private/toolchain:types.bzl", "PY_TOOLCHAIN")

def _colliding_wheel_impl(ctx):
    py_runtime = ctx.toolchains[PY_TOOLCHAIN].py3_runtime
    install_tree = ctx.actions.declare_directory(ctx.label.name + ".install")
    major = py_runtime.interpreter_version_info.major
    minor = py_runtime.interpreter_version_info.minor
    rel_site = "lib/python{}.{}/site-packages".format(major, minor)
    pkg = ctx.attr.top_level
    ctx.actions.run(
        executable = py_runtime.interpreter,
        arguments = [
            "-c",
            "import pathlib, sys; p = pathlib.Path(sys.argv[1]); p.mkdir(parents=True, exist_ok=True); (p / (sys.argv[2] + '.py')).write_text('')",
            "{}/{}".format(install_tree.path, rel_site),
            pkg,
        ],
        inputs = depset(transitive = [py_runtime.files]),
        outputs = [install_tree],
        toolchain = PY_TOOLCHAIN,
    )
    site_packages = "/".join([
        segment
        for segment in (ctx.workspace_name, ctx.label.package, install_tree.basename)
        if segment
    ] + [rel_site])
    wheel = make_wheel_record(
        top_levels = (pkg + ".py",),
        site_packages_rfpath = site_packages,
        install_tree = install_tree,
    )
    return [
        DefaultInfo(
            files = depset([install_tree]),
            runfiles = ctx.runfiles(files = [install_tree]),
        ),
        PyInfo(
            imports = depset([site_packages]),
            transitive_pyi_files = depset(),
            transitive_sources = depset([install_tree]),
            virtual_dependencies = depset(),
            virtual_resolutions = depset(),
        ),
        ImportDirsInfo(
            import_dirs = depset(own_import_dirs([site_packages], [install_tree], ctx.workspace_name)),
            pyi_import_dirs = depset(),
        ),
        PyWheelsInfo(wheels = depset([wheel])),
    ]

colliding_wheel = rule(
    implementation = _colliding_wheel_impl,
    attrs = {"top_level": attr.string(mandatory = True)},
    toolchains = [PY_TOOLCHAIN],
)

def _has(values, fragment):
    return any([fragment in value for value in values])

def _resolution_closure_test_impl(ctx):
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)

    runfiles = [f.short_path for f in target[DefaultInfo].default_runfiles.files.to_list()]
    sources = [f.short_path for f in target[PyInfo].transitive_sources.to_list()] if PyInfo in target else []
    imports = target[PyInfo].imports.to_list() if PyInfo in target else []
    wheels = [w.site_packages_rfpath for w in target[PyWheelsInfo].wheels.to_list()] if PyWheelsInfo in target else []

    for fragment in ctx.attr.expected_in_runfiles:
        asserts.true(env, _has(runfiles, fragment), "{} missing from runfiles".format(fragment))
    for fragment in ctx.attr.forbidden:
        asserts.false(env, _has(runfiles, fragment), "{} leaked into runfiles".format(fragment))
        asserts.false(env, _has(sources, fragment), "{} leaked into transitive_sources".format(fragment))
        asserts.false(env, _has(imports, fragment), "{} leaked into imports".format(fragment))
        asserts.false(env, _has(wheels, fragment), "{} leaked into PyWheelsInfo".format(fragment))

    return analysistest.end(env)

resolution_closure_test = analysistest.make(
    _resolution_closure_test_impl,
    attrs = {
        "expected_in_runfiles": attr.string_list(),
        "forbidden": attr.string_list(),
    },
)

def _image_layer_closure_test_impl(ctx):
    env = analysistest.begin(ctx)
    actions = analysistest.target_actions(env)
    input_paths = [
        f.short_path
        for action in actions
        for f in action.inputs.to_list()
    ]

    for fragment in ctx.attr.expected:
        asserts.true(env, _has(input_paths, fragment), "{} missing from image layer inputs".format(fragment))
    for fragment in ctx.attr.forbidden:
        asserts.false(env, _has(input_paths, fragment), "{} leaked into image layer inputs".format(fragment))

    return analysistest.end(env)

image_layer_closure_test = analysistest.make(
    _image_layer_closure_test_impl,
    attrs = {
        "expected": attr.string_list(),
        "forbidden": attr.string_list(),
    },
)

def _pex_closure_test_impl(ctx):
    env = analysistest.begin(ctx)
    pex_actions = [a for a in analysistest.target_actions(env) if a.mnemonic == "PyPex"]
    asserts.equals(env, 1, len(pex_actions), "expected one PyPex action")
    input_paths = [f.short_path for f in pex_actions[0].inputs.to_list()]

    for fragment in ctx.attr.expected:
        asserts.true(env, _has(input_paths, fragment), "{} missing from PyPex inputs".format(fragment))
    for fragment in ctx.attr.forbidden:
        asserts.false(env, _has(input_paths, fragment), "{} leaked into PyPex inputs".format(fragment))

    return analysistest.end(env)

pex_closure_test = analysistest.make(
    _pex_closure_test_impl,
    attrs = {
        "expected": attr.string_list(),
        "forbidden": attr.string_list(),
    },
)

def _select_resolutions_probe_impl(ctx):
    resolutions = [
        struct(virtual = k, target = v)
        for k, v in ctx.attr.resolutions.items()
    ]
    py_library_utils.select_virtual_resolutions(
        ctx.attr.virtual_deps,
        resolutions,
        max_steps = ctx.attr.max_steps,
    )
    return [DefaultInfo()]

select_resolutions_probe = rule(
    implementation = _select_resolutions_probe_impl,
    attrs = {
        "max_steps": attr.int(mandatory = True),
        "resolutions": attr.string_keyed_label_dict(providers = [PyInfo]),
        "virtual_deps": attr.string_list(mandatory = True),
    },
)
