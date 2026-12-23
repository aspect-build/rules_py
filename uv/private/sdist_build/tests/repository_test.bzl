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

_TOOLCHAIN = "@rules_rust//rust/toolchain:current_rust_toolchain"

# Label() is a loading-phase constructor; the fixture lives at module level.
# The canonical spelling mirrors what the extension hands the repo rule.
_TOOLCHAIN_LABEL = Label("@@rules_rust+//rust/toolchain:current_rust_toolchain")
_TOOLCHAIN_CANONICAL = str(_TOOLCHAIN_LABEL)
_TOOLCHAIN_TYPE_LABEL = Label("@@rules_rust+//rust:toolchain_type")
_TOOLCHAIN_TYPE = str(_TOOLCHAIN_TYPE_LABEL)
_CONSUMER_ALIAS_LABEL = Label("@@//tools:my_rust_toolchain")
_CONSUMER_ALIAS_CANONICAL = str(_CONSUMER_ALIAS_LABEL)

def _is_rust_build_test_impl(ctx):
    env = unittest.begin(ctx)
    is_rust = sdist_build_test_util.is_rust_build

    asserts.false(env, is_rust(None), "no inspection: nothing to detect")
    asserts.false(env, is_rust({}), "empty inspection: nothing to detect")
    asserts.true(env, is_rust({"build_backend": "maturin"}), "maturin is a Rust backend")
    asserts.true(
        env,
        is_rust({"build_backend": "setuptools.build_meta", "build_requires": ["setuptools", "Setuptools_Rust>=1.7"]}),
        "setuptools-rust in build requirements, whatever its spelling or specifier",
    )
    asserts.false(
        env,
        is_rust({"build_backend": "setuptools.build_meta", "build_requires": ["setuptools", "wheel"]}),
        "plain setuptools is not Rust",
    )
    asserts.false(
        env,
        is_rust({"build_backend": "setuptools.build_meta", "build_requires": ["setuptools"], "inferred_build_requires": ["setuptools-rust"]}),
        "setuptools-rust inferred from .rs files is a guess (zstandard's optional extension): no toolchain wiring",
    )
    asserts.false(env, is_rust({"build_backend": "mesonpy"}), "meson-python is not Rust")
    asserts.false(
        env,
        is_rust({"build_backend": "mesonpy", "inferred_build_requires": ["setuptools-rust"]}),
        "stray .rs files under a non-setuptools backend (numpy) do not make a Rust build",
    )
    asserts.true(
        env,
        is_rust({"build_backend": None, "build_requires": ["setuptools_rust"]}),
        "a bare setup.py declaring setuptools-rust in setup_requires is a Rust build",
    )
    asserts.false(
        env,
        is_rust({"build_backend": None, "inferred_build_requires": ["setuptools-rust"]}),
        "a bare setup.py with .rs sources and no declaration is not",
    )
    asserts.equals(env, "setuptools-rust", sdist_build_test_util.normalize_requirement("Setuptools_Rust>=1.7"))
    return unittest.end(env)

is_rust_build_test = unittest.make(_is_rust_build_test_impl)

def _rust_wiring_test_impl(ctx):
    env = unittest.begin(ctx)
    wiring = sdist_build_test_util.rust_wiring
    rust_inspection = {"build_backend": "maturin"}

    off = wiring(None, rust_inspection, ["//x:jdk"])
    asserts.equals(env, "", off.load_stmt, "no project rust_toolchain: nothing is wired")
    asserts.equals(env, "", off.target)
    asserts.equals(env, ["//x:jdk"], off.toolchains, "override toolchains pass through untouched")
    asserts.equals(env, None, off.rule_name, "no project rust_toolchain: the plain rule applies")
    asserts.equals(env, "", off.rust_bzl, "no project rust_toolchain: no generated .bzl")

    not_rust = wiring(_TOOLCHAIN_LABEL, {"build_backend": "mesonpy"}, [])
    asserts.equals(env, "", not_rust.load_stmt, "a non-Rust backend ignores the project rust_toolchain")
    asserts.equals(env, [], not_rust.toolchains)
    asserts.equals(env, None, not_rust.rule_name, "a non-Rust backend: the plain rule applies")

    on = wiring(_TOOLCHAIN_LABEL, rust_inspection, ["//x:jdk"], rust_toolchain_type = _TOOLCHAIN_TYPE_LABEL)
    asserts.false(env, "rust_layer.bzl" in on.load_stmt or "rust_host_sysroot" in on.target, "rust_host_sysroot is replaced by TARGET_EXEC_GROUP host attr")
    asserts.equals(
        env,
        ["//x:jdk"],
        on.toolchains,
        "only user override toolchains stay in toolchains; Rust comes from TARGET_EXEC_GROUP",
    )
    asserts.true(env, "cargo_lock.bzl" in on.load_stmt and "cargo_lock_generator" in on.load_stmt, "load() for the lock generator")
    asserts.equals(env, "pep517_rust_native_whl", on.rule_name, "rust builds instantiate the exec-group rule")
    asserts.true(
        env,
        'make_rust_native_whl_rule(\n    Label("{}"),\n    Label("{}"),\n)'.format(_TOOLCHAIN_TYPE, _TOOLCHAIN_CANONICAL) in on.rust_bzl,
        "the generated .bzl pins both rust_toolchain_type and rust_toolchain; got: " + on.rust_bzl,
    )

    with_src = wiring(
        _TOOLCHAIN_LABEL,
        {"build_backend": "maturin", "cargo_manifest": "pkg-1.0/crates/ext/Cargo.toml", "cargo_workspace_root": "pkg-1.0"},
        [],
        src = "@@sdist__pkg//file",
        rust_toolchain_type = _TOOLCHAIN_TYPE_LABEL,
    )
    asserts.true(
        env,
        'cargo_lock_generator(\n    name = "cargo_lock",\n    manifest = "pkg-1.0/crates/ext/Cargo.toml",\n    workspace_root = "pkg-1.0",\n    rust_toolchain = "{}",\n    sdist = "@@sdist__pkg//file",\n)'.format(_TOOLCHAIN_CANONICAL) in with_src.target,
        "a `bazel run` lock generator carries both manifest and workspace_root; got: " + with_src.target,
    )

    with_patches = wiring(
        _TOOLCHAIN_LABEL,
        {"build_backend": "maturin", "cargo_manifest": "pkg-1.0/Cargo.toml", "cargo_workspace_root": "pkg-1.0"},
        [],
        src = "@@sdist__pkg//file",
        pre_build_patches = ["//third_party:dep.patch"],
        pre_build_patch_strip = 2,
        rust_toolchain_type = _TOOLCHAIN_TYPE_LABEL,
    )
    asserts.true(
        env,
        'pre_build_patches = ["//third_party:dep.patch"],\n    pre_build_patch_strip = 2,' in with_patches.target,
        "the generator locks the patched sources, the same ones the wheel build sees; got: " + with_patches.target,
    )
    declared = wiring(_TOOLCHAIN_LABEL, rust_inspection, [], src = "@@sdist__pkg//file", lock_output = "third_party/pkg.Cargo.lock", rust_toolchain_type = _TOOLCHAIN_TYPE_LABEL)
    asserts.true(
        env,
        '    name = "cargo_lock",\n    output = "third_party/pkg.Cargo.lock",\n' in declared.target,
        "a declared lock is regenerated in place; got: " + declared.target,
    )

    aliased = wiring(
        _CONSUMER_ALIAS_LABEL,
        rust_inspection,
        [],
        rust_toolchain_type = _TOOLCHAIN_TYPE_LABEL,
    )
    asserts.true(
        env,
        'make_rust_native_whl_rule(\n    Label("{}"),\n    Label("{}"),\n)'.format(_TOOLCHAIN_TYPE, _CONSUMER_ALIAS_CANONICAL) in aliased.rust_bzl,
        "an explicit toolchain_type overrides repo inference for consumer aliases; got: " + aliased.rust_bzl,
    )
    asserts.equals(
        env,
        [],
        aliased.toolchains,
    )
    return unittest.end(env)

rust_wiring_test = unittest.make(_rust_wiring_test_impl)

# Label() is a loading-phase constructor; the fixtures live at module level.
_NESTED_LOCK = Label("@@//third_party:pkg.Cargo.lock")
_ROOT_LOCK = Label("@@//:pkg.Cargo.lock")
_FOREIGN_LOCK = Label("@@other_repo//x:Cargo.lock")

def _lock_output_test_impl(ctx):
    env = unittest.begin(ctx)
    lock_output = sdist_build_test_util.lock_output
    asserts.equals(env, "", lock_output(None), "no declared lock: the generator picks its default name")
    asserts.equals(env, "third_party/pkg.Cargo.lock", lock_output(_NESTED_LOCK))
    asserts.equals(env, "pkg.Cargo.lock", lock_output(_ROOT_LOCK), "root-package labels have no directory")
    asserts.equals(env, "", lock_output(_FOREIGN_LOCK), "another repository cannot be written to")
    return unittest.end(env)

lock_output_test = unittest.make(_lock_output_test_impl)

def _crate_vendoring_test_impl(ctx):
    env = unittest.begin(ctx)
    asserts.equals(
        env,
        "https://static.crates.io/crates/ahash/ahash-0.8.11.crate",
        sdist_build_test_util.crate_url("ahash", "0.8.11"),
    )
    crates_io = "registry+https://github.com/rust-lang/crates.io-index"
    ok = {"name": "ahash", "version": "0.8.11", "source": crates_io, "checksum": "e89d"}
    git = {"name": "pyo3-fork", "version": "0.22.0", "source": "git+https://github.com/x/pyo3#abc", "checksum": ""}
    unchecked = {"name": "odd", "version": "1.0.0", "source": crates_io, "checksum": ""}
    asserts.equals(env, [], sdist_build_test_util.unsupported_crate_sources([ok]), "crates.io with a checksum vendors fine")
    asserts.equals(env, '\n    cargo_lock = "@@//pkg:Cargo.lock",', sdist_build_test_util.cargo_lock_attr("@@//pkg:Cargo.lock"))
    asserts.equals(
        env,
        ["pyo3-fork@0.22.0 (git+https://github.com/x/pyo3#abc)", "odd@1.0.0 (" + crates_io + ")"],
        sdist_build_test_util.unsupported_crate_sources([ok, git, unchecked]),
        "git sources and checksum-less entries cannot be vendored hermetically",
    )
    return unittest.end(env)

crate_vendoring_test = unittest.make(_crate_vendoring_test_impl)

def _missing_rust_toolchain_test_impl(ctx):
    env = unittest.begin(ctx)
    missing = sdist_build_test_util.missing_rust_toolchain
    maturin = {"build_backend": "maturin"}
    st_rust = {"build_backend": "setuptools.build_meta", "build_requires": ["setuptools-rust>=1.7"]}

    asserts.equals(env, None, missing("r", "", {"build_backend": "mesonpy"}, []), "not Rust: nothing to demand")
    asserts.equals(env, None, missing("r", "@rules_rust//rust/toolchain:current_rust_toolchain", maturin, []), "declared toolchain")
    asserts.equals(env, None, missing("r", "", maturin, ["//tools:my_rust_toolchain"]), "hand-wired toolchains are trusted")
    asserts.equals(
        env,
        None,
        missing("r", "", {"build_backend": "setuptools.build_meta", "build_requires": ["setuptools", "cffi"], "inferred_build_requires": ["setuptools-rust"]}, []),
        "inferred setuptools-rust is a guess (zstandard's optional rust-ext): neither wired nor demanded",
    )

    msg = missing("sdist_build__x__pkg__1_0", "", maturin, [])
    asserts.true(env, msg != None and "its build backend is maturin" in msg and "uv.rust_toolchain(toolchain" in msg, "got: {}".format(msg))
    msg = missing("r", "", st_rust, [])
    asserts.true(env, msg != None and "setuptools-rust is among its declared build requirements" in msg, "got: {}".format(msg))

    missing_type = sdist_build_test_util.missing_rust_toolchain_type
    asserts.equals(env, None, missing_type("r", None, None))
    asserts.equals(env, None, missing_type("r", _TOOLCHAIN_LABEL, _TOOLCHAIN_TYPE_LABEL))
    type_err = missing_type("r", _TOOLCHAIN_LABEL, None)
    asserts.true(
        env,
        type_err != None and "requires `rust_toolchain_type`" in type_err,
        "rust_toolchain without rust_toolchain_type must fail; got: {}".format(type_err),
    )
    return unittest.end(env)

missing_rust_toolchain_test = unittest.make(_missing_rust_toolchain_test_impl)

def _configure_result_test_impl(ctx):
    env = unittest.begin(ctx)
    check = sdist_build_test_util.check_configure_result

    asserts.equals(env, None, check("r", 0, "", False), "exit 0 succeeds")
    asserts.equals(env, None, check("r", 0, "", True), "exit 0 with cargo_lock succeeds")
    asserts.equals(env, None, check("r", 1, "transient error", False), "exit 1 without cargo_lock falls back")

    hard_err = check("r", 2, "malformed Cargo.lock", False)
    asserts.true(
        env,
        hard_err != None and "malformed Cargo.lock" in hard_err and "r" in hard_err,
        "exit 2 must fail even without a declared cargo_lock; got: {}".format(hard_err),
    )

    lock_err = check("r", 1, "unexpected failure", True)
    asserts.true(
        env,
        lock_err != None and "unexpected failure" in lock_err,
        "any nonzero exit must fail when cargo_lock is declared; got: {}".format(lock_err),
    )
    return unittest.end(env)

configure_result_test = unittest.make(_configure_result_test_impl)

def _cargo_lock_wiring_test_impl(ctx):
    env = unittest.begin(ctx)
    wire = sdist_build_test_util.cargo_lock_wiring
    crate = {"name": "ahash", "version": "0.8.11", "source": "registry+https://github.com/rust-lang/crates.io-index", "checksum": "e89d"}

    non_empty = wire("r", [crate], _NESTED_LOCK, True, workspace_root_rel = "src/_bcrypt")
    asserts.true(env, non_empty.vendor)
    asserts.equals(
        env,
        '\n    cargo_lock = "@@//third_party:pkg.Cargo.lock",\n    cargo_workspace_root = "src/_bcrypt",',
        non_empty.cargo_lock_attr,
    )
    asserts.equals(env, None, non_empty.warning)
    asserts.equals(env, None, non_empty.error)

    workspace_only_declared = wire("r", [], _NESTED_LOCK, True)
    asserts.false(env, workspace_only_declared.vendor, "valid empty lock needs no vendor directory")
    asserts.equals(
        env,
        '\n    cargo_lock = "@@//third_party:pkg.Cargo.lock",',
        workspace_only_declared.cargo_lock_attr,
        "a valid workspace-only cargo_lock override must still be forwarded to the build",
    )
    asserts.equals(env, None, workspace_only_declared.warning, "a valid workspace-only lock must not emit the missing-lock warning")
    asserts.equals(env, None, workspace_only_declared.error)

    workspace_only_shipped = wire("r", [], None, True)
    asserts.false(env, workspace_only_shipped.vendor)
    asserts.equals(env, "", workspace_only_shipped.cargo_lock_attr)
    asserts.equals(env, None, workspace_only_shipped.warning)
    asserts.equals(env, None, workspace_only_shipped.error)

    no_lock = wire("r", None, None, True)
    asserts.false(env, no_lock.vendor)
    asserts.equals(env, "", no_lock.cargo_lock_attr)
    asserts.true(env, no_lock.warning != None and "ships no Cargo.lock" in no_lock.warning)
    asserts.equals(env, None, no_lock.error)

    declared_but_missing_graph = wire("r", None, _NESTED_LOCK, True)
    asserts.true(env, declared_but_missing_graph.error != None and "cargo_lock" in declared_but_missing_graph.error)

    declared_not_rust = wire("r", None, _NESTED_LOCK, False)
    asserts.true(env, declared_not_rust.error != None and "not wired for a Rust build" in declared_not_rust.error)

    plain_native = wire("r", None, None, False)
    asserts.false(env, plain_native.vendor)
    asserts.equals(env, "", plain_native.cargo_lock_attr)
    asserts.equals(env, None, plain_native.warning)
    asserts.equals(env, None, plain_native.error)

    declared_pure_python = wire("r", [crate], _NESTED_LOCK, False, is_native = False)
    asserts.true(
        env,
        declared_pure_python.error != None and "pure-Python" in declared_pure_python.error,
        "a declared cargo_lock on a pure-Python sdist must fail explicitly; got: {}".format(declared_pure_python.error),
    )

    plain_pure_python = wire("r", None, None, False, is_native = False)
    asserts.false(env, plain_pure_python.vendor)
    asserts.equals(env, "", plain_pure_python.cargo_lock_attr)
    asserts.equals(env, None, plain_pure_python.warning)
    asserts.equals(env, None, plain_pure_python.error)
    return unittest.end(env)

cargo_lock_wiring_test = unittest.make(_cargo_lock_wiring_test_impl)

def _pre_build_patch_cargo_layout_test_impl(ctx):
    env = unittest.begin(ctx)
    check = sdist_build_test_util.pre_build_patch_cargo_layout_error

    dep_patch = "--- a/Cargo.toml\n+++ b/Cargo.toml\n@@ -1,2 +1,3 @@\n [dependencies]\n bstr = \"1.5.0\"\n+cfg-if = \"1.0.0\"\n"
    asserts.equals(env, None, check("r", [("//p:deps.patch", dep_patch)]), "normal dependency edits in Cargo.toml are allowed")

    manifest_patch = "--- a/pyproject.toml\n+++ b/pyproject.toml\n@@ -1,2 +1,3 @@\n [tool.maturin]\n+manifest-path = \"other/Cargo.toml\"\n"
    err = check("r", [("//p:manifest.patch", manifest_patch)])
    asserts.true(env, err != None and "manifest-path" in err, "patching manifest-path must fail; got: {}".format(err))

    st_rust_patch = "--- a/pyproject.toml\n+++ b/pyproject.toml\n@@ -1,2 +1,4 @@\n+[[tool.setuptools-rust.ext-modules]]\n+path = \"rust/Cargo.toml\"\n"
    err = check("r", [("//p:st.patch", st_rust_patch)])
    asserts.true(env, err != None and "setuptools-rust" in err, "patching [tool.setuptools-rust] must fail; got: {}".format(err))

    ws_patch = "--- a/Cargo.toml\n+++ b/Cargo.toml\n@@ -1,2 +1,3 @@\n+[workspace]\n+members = [\"crates/*\"]\n"
    err = check("r", [("//p:ws.patch", ws_patch)])
    asserts.true(env, err != None and "[workspace]" in err, "patching [workspace] must fail; got: {}".format(err))

    ctx_members_patch = (
        "--- a/Cargo.toml\n+++ b/Cargo.toml\n" +
        "@@ -1,3 +1,3 @@\n [workspace]\n-members = [\"crates/a\"]\n+members = [\"crates/a\", \"crates/b\"]\n"
    )
    err = check("r", [("//p:members.patch", ctx_members_patch)])
    asserts.true(env, err != None and "[workspace]" in err, "editing members under context [workspace] must fail; got: {}".format(err))

    pkg_ws_patch = (
        "--- a/crates/a/Cargo.toml\n+++ b/crates/a/Cargo.toml\n" +
        "@@ -1,2 +1,3 @@\n [package]\n name = \"a\"\n+workspace = \"../..\"\n"
    )
    err = check("r", [("//p:pkg_ws.patch", pkg_ws_patch)])
    asserts.true(env, err != None and "[workspace]" in err, "adding package.workspace must fail; got: {}".format(err))

    ctx_st_path_patch = (
        "--- a/pyproject.toml\n+++ b/pyproject.toml\n" +
        "@@ -1,3 +1,3 @@\n [[tool.setuptools-rust.ext-modules]]\n target = \"pkg._ext\"\n-path = \"a/Cargo.toml\"\n+path = \"b/Cargo.toml\"\n"
    )
    err = check("r", [("//p:st_path.patch", ctx_st_path_patch)])
    asserts.true(env, err != None and "setuptools-rust" in err, "editing path under context setuptools-rust must fail; got: {}".format(err))
    return unittest.end(env)

pre_build_patch_cargo_layout_test = unittest.make(_pre_build_patch_cargo_layout_test_impl)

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
            cargo_lock = None,
            rust_toolchain = None,
            rust_toolchain_type = None,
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
