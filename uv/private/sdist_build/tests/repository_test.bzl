"""Unit tests for sdist_build's BUILD-template helpers."""

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//uv/private/sdist_build:repository.bzl", "sdist_build_test_util")

def _config_settings_attr_test_impl(ctx):
    env = unittest.begin(ctx)
    render = sdist_build_test_util.config_settings_attr

    asserts.equals(env, "", render({}), "unset config_settings must add nothing to the rule call")
    asserts.equals(
        env,
        '\n    config_settings = {\n        "cmake.define.FOO": ["1"],\n        "setup-args": ["-Dblas=none", "-Dlapack=none"],\n    },',
        render({
            "setup-args": ["-Dblas=none", "-Dlapack=none"],
            "cmake.define.FOO": ["1"],
        }),
        "keys render sorted, values as Starlark string lists in declared order",
    )
    asserts.equals(
        env,
        '\n    config_settings = {\n        "quote\\"d": ["back\\\\slash"],\n    },',
        render({'quote"d': ["back\\slash"]}),
        "quotes and backslashes in keys and values must render as valid Starlark literals",
    )
    return unittest.end(env)

config_settings_attr_test = unittest.make(_config_settings_attr_test_impl)

def _env_attr_test_impl(ctx):
    env = unittest.begin(ctx)
    render = sdist_build_test_util.env_attr

    asserts.equals(env, "", render({}), "unset env must add nothing to the rule call")
    asserts.equals(
        env,
        '\n    env = {\n        "CFLAGS": "-DMSG=\\"hi\\"",\n        "JAVA_HOME": "$(JAVABASE)",\n    },',
        render({
            "JAVA_HOME": "$(JAVABASE)",
            "CFLAGS": '-DMSG="hi"',
        }),
        "keys render sorted; quotes in values must render as valid Starlark literals",
    )
    return unittest.end(env)

env_attr_test = unittest.make(_env_attr_test_impl)

def _fake_path(path_str, exists = True, parent = None):
    return struct(
        exists = exists,
        dirname = parent,
        basename = path_str.rsplit("/", 1)[-1],
        readdir = lambda: [],
    )

def _run_sdist_build(configure_command, exec_result = None, archive_exists = True):
    """Run sdist_build's implementation with a fake repository_ctx."""
    deleted = []
    executed = []
    events = []
    files = {}
    metadata = []

    empty_dir = struct(exists = True, readdir = lambda: [])
    src_path = _fake_path("/fake/pkg-1.0.tar.gz", exists = archive_exists, parent = empty_dir)
    ctx_path = _fake_path("_configure_context.json", exists = True, parent = empty_dir)

    def _path(arg):
        if arg == "_configure_context.json":
            return ctx_path
        return src_path

    def _execute(cmd, timeout = 30):
        executed.append((cmd, timeout))
        events.append("execute")
        return exec_result

    def _watch(target):
        events.append("watch " + target.basename)

    def _file(name, content = ""):
        files[name] = content

    def _delete(target):
        deleted.append(target)

    def _repo_metadata(reproducible = False):
        entry = struct(reproducible = reproducible)
        metadata.append(entry)
        return entry

    rctx = struct(
        name = "sdist_build__test__pkg__1_0",
        original_name = "sdist_build__test__pkg__1_0",
        attr = struct(
            src = "@sdist__pkg//file",
            deps = [],
            available_deps_file = "available_deps.json",
            build_deps_file = None,
            package_install = "",
            is_native = "auto",
            configure_command = configure_command,
            version = "1.0",
            monitor_memory = False,
            resource_set = "default",
            pre_build_patches = [],
            pre_build_patch_strip = 1,
            extra_toolchains = [],
            extra_cc_deps = [],
            extra_env = {},
            config_settings = {},
        ),
        read = lambda _label: "{}",
        path = _path,
        watch = _watch,
        execute = _execute,
        file = _file,
        delete = _delete,
        getenv = lambda _name, default = None: default,
        repo_metadata = _repo_metadata,
    )
    result = sdist_build_test_util.sdist_build_impl(rctx)
    return struct(
        result = result,
        deleted = deleted,
        events = events,
        executed = executed,
        files = files,
        metadata = metadata,
    )

def _repo_metadata_reproducible_test_impl(ctx):
    env = unittest.begin(ctx)

    # No configure_command: depends only on declared inputs -> reproducible.
    no_tool = _run_sdist_build(configure_command = [])
    asserts.equals(env, True, no_tool.result.reproducible, "no configure_command should be reproducible")
    asserts.equals(env, 0, len(no_tool.executed), "no configure_command should not execute anything")

    # Tool explicitly opts in with `"reproducible": true`.
    opt_in = _run_sdist_build(
        configure_command = ["fake_tool"],
        exec_result = struct(return_code = 0, stdout = '{"is_native": false, "reproducible": true}', stderr = ""),
    )
    asserts.equals(env, True, opt_in.result.reproducible, "explicit reproducible=true should be reproducible")
    asserts.equals(
        env,
        ["watch pkg-1.0.tar.gz", "execute"],
        opt_in.events,
        "the archive must be watched before the configure tool reads it, so its bytes key the repo",
    )
    asserts.equals(env, 1, len(opt_in.deleted), "scratch _configure_context.json should be deleted")

    # Tool explicitly reports `"reproducible": false`.
    opt_out = _run_sdist_build(
        configure_command = ["fake_tool"],
        exec_result = struct(return_code = 0, stdout = '{"is_native": false, "reproducible": false}', stderr = ""),
    )
    asserts.equals(env, False, opt_out.result.reproducible, "explicit reproducible=false must not be reproducible")
    asserts.equals(env, 1, len(opt_out.deleted), "scratch _configure_context.json should be deleted")

    # Third-party tool omits `"reproducible"`: opt-in means default non-reproducible.
    omitted = _run_sdist_build(
        configure_command = ["fake_tool"],
        exec_result = struct(return_code = 0, stdout = '{"is_native": false}', stderr = ""),
    )
    asserts.equals(env, False, omitted.result.reproducible, "omitting reproducible must stay non-reproducible")

    # Non-boolean truthy value must not opt in.
    non_bool = _run_sdist_build(
        configure_command = ["fake_tool"],
        exec_result = struct(return_code = 0, stdout = '{"is_native": false, "reproducible": "true"}', stderr = ""),
    )
    asserts.equals(env, False, non_bool.result.reproducible, "non-bool reproducible value must not opt in")

    # Tool failure (non-zero exit / timeout): non-reproducible, scratch cleaned up.
    failed = _run_sdist_build(
        configure_command = ["fake_tool"],
        exec_result = struct(return_code = 1, stdout = "", stderr = "timeout"),
    )
    asserts.equals(env, False, failed.result.reproducible, "failed configure tool must not be reproducible")
    asserts.equals(env, 1, len(failed.deleted), "scratch _configure_context.json should be deleted on failure")

    # Configure command configured, but archive path could not be resolved: non-reproducible.
    missing_archive = _run_sdist_build(
        configure_command = ["fake_tool"],
        archive_exists = False,
    )
    asserts.equals(env, False, missing_archive.result.reproducible, "unresolvable archive with configure_command must not be reproducible")

    return unittest.end(env)

repo_metadata_reproducible_test = unittest.make(_repo_metadata_reproducible_test_impl)
