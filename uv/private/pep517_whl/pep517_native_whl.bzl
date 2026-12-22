"""PEP 517 sdist to platform-specific whl build rule.

Uses `python -m build` (the pypa/build frontend) which delegates to whatever
build backend the sdist declares in its `[build-system]` table.
"""

load("@bazel_lib//lib:resource_sets.bzl", "resource_set")
load("@bazel_skylib//rules:common_settings.bzl", "BuildSettingInfo")
load("@rules_cc//cc:action_names.bzl", "ACTION_NAMES")
load("@rules_cc//cc/common:cc_common.bzl", "cc_common")
load("@rules_cc//cc/common:cc_info.bzl", "CcInfo")
load("//py/private:transitions.bzl", "reset_dep_group_transition")
load("//py/private/interpreter:versions.bzl", "PLATFORMS")
load("//py/private/toolchain:types.bzl", "EXEC_TOOLS_TOOLCHAIN", "NATIVE_BUILD_TOOLCHAIN", "PY_TOOLCHAIN")
load(":cc_deps.bzl", "cc_deps_args_and_inputs")
load(":cc_layer.bzl", "CC_LAYER_ATTRS", "extract_cc_layer", "extract_msvc_layer")
load(
    ":common.bzl",
    "PEP517_WHL_ATTRS",
    "TARGET_EXEC_GROUP",
    "common_env",
    "config_setting_args",
    "memory_args",
    "patch_args_and_inputs",
    "wheel_providers",
)

_CC_TOOLCHAIN_TYPE = Label("@bazel_tools//tools/cpp:toolchain_type")

# TemplateVariableInfo make-variable -> build helper env key, for the
# toolchains a native build commonly layers in: rules_rust's
# current_rust_toolchain (CARGO/RUSTC and its generated RUST_SYSROOT, where
# rustc and rust-std meet whatever repositories they were fetched into), an
# exec-configured rust sysroot layer (RUST_HOST_SYSROOT), a Java runtime
# (JAVA/JAVABASE) and an Ant layer (ANT_HOME/ANT_BIN_DIR). The env keys are
# the helper's contract (build_helper.py absolutizes exactly this set).
_DERIVED_ENV = {
    "CARGO": "CARGO",
    "RUSTC": "RUSTC",
    "RUST_SYSROOT": "RULES_PY_RUST_SYSROOT",
    "RUST_HOST_SYSROOT": "RULES_PY_RUST_HOST_SYSROOT",
    "JAVA": "JAVA",
    "JAVABASE": "JAVA_HOME",
    "ANT_HOME": "ANT_HOME",
    "ANT_BIN_DIR": "RULES_PY_ANT_BIN_DIR",
}
_EXECROOT_MARKER = "__RULES_PY_EXECROOT__"
_INFER_CXX_COMPANION = "RULES_PY_INFER_CXX_COMPANION"

# CcToolchainInfo.compiler values that cl.exe builds are driven by.
_MSVC_COMPILERS = ["msvc-cl"]
_RUST_TOOLCHAIN_VARS = ("CARGO", "RUSTC", "RUST_SYSROOT", "RUST_HOST_SYSROOT")
_RUST_TOOLCHAIN_ENV_KEYS = ("CARGO", "RUSTC", "RUST_SYSROOT", "RUST_HOST_SYSROOT", "RULES_PY_RUST_SYSROOT", "RULES_PY_RUST_HOST_SYSROOT")

def _collect_toolchain_inputs_and_vars(ctx, exec_group_rust_toolchain = None, exec_group_rust_host_toolchain = None):
    """Gather files + Make-variable substitutions from the toolchain attributes.

    Each target passed via the rule's `toolchains = [...]` or
    `build_toolchains = [...]` attribute is inspected for providers:
      - DefaultInfo            -> files + default_runfiles added to action inputs
      - ToolchainInfo.all_files -> added to action inputs
      - TemplateVariableInfo   -> variables collected for `$(VAR)` expansion in `env`

    Pattern mirrors rules_rust's cargo_build_script
    (see cargo/private/cargo_build_script.bzl).

    Args:
        ctx: the rule context.
        exec_group_rust_toolchain: the rust ToolchainInfo resolved inside
            TARGET_EXEC_GROUP, or None. When present, CARGO, RUSTC, and
            RUST_SYSROOT (target std) come from it, and conflicting Rust
            toolchain variables in `toolchains` or `env` fail explicitly.
        exec_group_rust_host_toolchain: the target resolved with
            `config.exec(exec_group = TARGET_EXEC_GROUP)`, providing the host
            std (RUST_HOST_SYSROOT) and its files for the wheel execution
            platform, or None.

    Returns:
        (extra_inputs, known_variables): depsets added to the action inputs
        and the make-variable substitutions for `env`.
    """
    extra_inputs = []
    known_variables = {}
    for target in ctx.attr.toolchains + ctx.attr.build_toolchains:
        if exec_group_rust_toolchain != None and platform_common.TemplateVariableInfo in target:
            conflicts = [
                var
                for var in _RUST_TOOLCHAIN_VARS
                if var in target[platform_common.TemplateVariableInfo].variables
            ]
            if conflicts:
                fail(
                    "{}: extra toolchain {} exports Rust toolchain variable(s) ({}) while `uv.rust_toolchain()` is active. ".format(
                        ctx.label,
                        target.label,
                        ", ".join(conflicts),
                    ) + "Remove the duplicate Rust toolchain from `uv.override_package(toolchains = ...)` to avoid mixing toolchains.",
                )
        if DefaultInfo in target:
            extra_inputs.append(target[DefaultInfo].files)

            # `default_runfiles` can be None on some target types — guard it.
            default_runfiles = target[DefaultInfo].default_runfiles
            if default_runfiles:
                extra_inputs.append(default_runfiles.files)
        if platform_common.ToolchainInfo in target:
            all_files = getattr(target[platform_common.ToolchainInfo], "all_files", None)
            if all_files:
                if type(all_files) == "list":
                    all_files = depset(all_files)
                extra_inputs.append(all_files)
        if platform_common.TemplateVariableInfo in target:
            known_variables.update(target[platform_common.TemplateVariableInfo].variables)
    if exec_group_rust_toolchain != None:
        env_conflicts = [key for key in _RUST_TOOLCHAIN_ENV_KEYS if key in ctx.attr.env]
        if env_conflicts:
            fail(
                "{}: `env` sets Rust toolchain variable(s) ({}) while `uv.rust_toolchain()` is active. ".format(
                    ctx.label,
                    ", ".join(env_conflicts),
                ) + "Remove them from `uv.override_package(env = ...)` to avoid mixing toolchains.",
            )
        all_files = getattr(exec_group_rust_toolchain, "all_files", None)
        if all_files:
            extra_inputs.append(all_files)
        tvi = getattr(exec_group_rust_toolchain, "make_variables", None)
        if tvi:
            for var in ("CARGO", "RUSTC", "RUST_SYSROOT"):
                if var in tvi.variables:
                    known_variables[var] = tvi.variables[var]
        if "RUST_SYSROOT" not in known_variables:
            sysroot = getattr(exec_group_rust_toolchain, "sysroot", None)
            if sysroot:
                known_variables["RUST_SYSROOT"] = sysroot
    if exec_group_rust_host_toolchain != None:
        if DefaultInfo in exec_group_rust_host_toolchain:
            extra_inputs.append(exec_group_rust_host_toolchain[DefaultInfo].files)
            default_runfiles = exec_group_rust_host_toolchain[DefaultInfo].default_runfiles
            if default_runfiles:
                extra_inputs.append(default_runfiles.files)
        host_tc = exec_group_rust_host_toolchain[platform_common.ToolchainInfo]
        host_files = getattr(host_tc, "all_files", None)
        if host_files:
            extra_inputs.append(host_files)
        host_sysroot = getattr(host_tc, "sysroot", None)
        if not host_sysroot and platform_common.TemplateVariableInfo in exec_group_rust_host_toolchain:
            host_sysroot = exec_group_rust_host_toolchain[platform_common.TemplateVariableInfo].variables.get("RUST_SYSROOT")
        if host_sysroot:
            known_variables["RUST_HOST_SYSROOT"] = host_sysroot
    return extra_inputs, known_variables

def _cc_toolchain_inputs_and_tools(ctx):
    """Return the target execution group's C++ files and selected build tools."""
    cc_toolchain = ctx.exec_groups[TARGET_EXEC_GROUP].toolchains[_CC_TOOLCHAIN_TYPE]
    if hasattr(cc_toolchain, "cc_provider_in_toolchain") and hasattr(cc_toolchain, "cc"):
        cc_toolchain = cc_toolchain.cc
    if not cc_toolchain or not hasattr(cc_toolchain, "all_files"):
        return None, {}, False
    files = cc_toolchain.all_files

    # Minimal C++ ToolchainInfo implementations can still supply a compiler
    # and its files without a CcToolchainInfo feature configuration.
    if not hasattr(cc_toolchain, "ar_executable"):
        compiler = getattr(cc_toolchain, "compiler_executable", None)
        if not compiler:
            return files, {}, False
        return files, {"CC": compiler, "CXX": compiler}, True

    feature_configuration = cc_common.configure_features(
        ctx = ctx,
        cc_toolchain = cc_toolchain,
        requested_features = ctx.features,
        unsupported_features = ctx.disabled_features,
    )
    action_names = {
        "AR": ACTION_NAMES.cpp_link_static_library,
        "CC": ACTION_NAMES.c_compile,
        "CXX": ACTION_NAMES.cpp_compile,
        "LD": ACTION_NAMES.cpp_link_dynamic_library,
        "STRIP": ACTION_NAMES.strip,
    }

    tools = {
        key: cc_common.get_tool_for_action(
            feature_configuration = feature_configuration,
            action_name = action_name,
        )
        for key, action_name in action_names.items()
        if cc_common.action_is_enabled(
            feature_configuration = feature_configuration,
            action_name = action_name,
        )
    }

    missing = [key for key in action_names if not tools.get(key)]
    infer_cxx = "CXX" in missing
    if missing:
        # Legacy toolchains may omit action configs, while action-only providers may
        # fabricate legacy executable fields; fallbacks must therefore appear in
        # all_files. tool_paths shims may still lack driver-relative sibling tools.
        file_paths = set([file.path for file in files.to_list()])
        legacy_tools = {
            "AR": cc_toolchain.ar_executable,
            "CC": cc_toolchain.compiler_executable,
            "CXX": cc_toolchain.compiler_executable,
            "LD": cc_toolchain.ld_executable,
            "STRIP": cc_toolchain.strip_executable,
        }
        tools.update({key: legacy_tools[key] for key in missing if legacy_tools[key] in file_paths})

    infer_cxx = infer_cxx or tools.get("CXX") == tools.get("CC")
    return files, {key: value for key, value in tools.items() if value}, infer_cxx

_PYTHON_CPU_MAP = {
    "x86_64": "x86_64",
    "aarch64": "aarch64",
    "x86": "i686",
    # armv7 CPython reports "linux-armv7l"; build_helper's tag validation
    # expects the same spelling.
    "arm": "armv7l",
}

# Deployment-target floor for the macOS platform string when the real value
# is unknown: 11.0 is the first macOS release with arm64 support, so it is
# the most conservative version every hermetic arm64 interpreter satisfies.
# build_helper re-derives the real value from the target sysconfigdata's
# MACOSX_DEPLOYMENT_TARGET whenever that file is available.
_MACOS_DEPLOYMENT_FALLBACK = "11.0"

def _target_python_artifacts(runtime):
    """Collect the target interpreter files a cross build must see.

    One pass over the runtime's file tree: the _sysconfigdata*.py module
    (faked into the backend via _PYTHON_SYSCONFIGDATA_NAME) and the
    include/pythonX.Y header tree — the compile must use the target's
    Python.h/pyconfig.h, not the exec runtime's, or the wheel is built
    against the wrong ABI.
    """
    if not runtime or not hasattr(runtime, "interpreter_version_info"):
        return struct(sysconfig = None, include_files = [], include_dir = None)
    info = runtime.interpreter_version_info
    lib_prefix = "lib/python{}.{}".format(info.major, info.minor)
    include_marker = "/include/python{}.{}".format(info.major, info.minor)
    sysconfig_file = None
    include_files = []
    include_dir = None
    for f in runtime.files.to_list():
        if f.basename.startswith("_sysconfigdata") and f.basename.endswith(".py") and lib_prefix in f.path:
            sysconfig_file = f
        elif include_marker in f.path:
            include_files.append(f)
            if f.basename == "pyconfig.h":
                include_dir = f.dirname
    return struct(
        sysconfig = sysconfig_file,
        include_files = include_files,
        include_dir = include_dir,
    )

def _windows_python_artifacts(runtime):
    """Collect the Windows interpreter files an MSVC build compiles and links against.

    CPython for Windows keeps its headers in `include/` and its import
    libraries in `libs/`: `Python.h` and `pyconfig.h` for cl.exe and
    `python3*.lib` for link.exe.
    """
    files = runtime.files.to_list() if runtime and getattr(runtime, "files", None) else []
    include_dir = None
    lib_files = []
    for f in files:
        if f.basename == "pyconfig.h" and f.dirname.endswith("/include"):
            include_dir = f.dirname
        elif f.extension == "lib" and f.basename.startswith("python3") and f.dirname.endswith("/libs"):
            lib_files.append(f)
    include_files = [f for f in files if include_dir and f.path.startswith(include_dir + "/")]
    return struct(
        include_files = include_files,
        include_dir = include_dir,
        lib_files = lib_files,
        lib_dir = lib_files[0].dirname if lib_files else None,
    )

def _windows_path_list(*values):
    """Join `;` separated Windows path lists, dropping empty entries."""
    return ";".join([entry for value in values for entry in value.split(";") if entry])

def _derive_python_host_platform(target_os, target_cpu):
    """Derive _PYTHON_HOST_PLATFORM from target platform constraints.

    Linux: libc does not affect the platform string — always linux-{cpu}.
    macOS: uses arm64 (not aarch64) and requires a version component,
    defaulting to _MACOS_DEPLOYMENT_FALLBACK when the interpreter's real
    deployment target is not known.
    """
    if target_os == "linux":
        return "linux-" + _PYTHON_CPU_MAP.get(target_cpu, target_cpu)
    if target_os == "darwin":
        cpu = "arm64" if target_cpu == "aarch64" else target_cpu
        return "macosx-{}-{}".format(_MACOS_DEPLOYMENT_FALLBACK, cpu)
    return None

def _interpreter_platform_triple(runtime):
    """Best-effort platform triple of the repo a PyRuntimeInfo comes from.

    Interpreter repositories encode the PBS platform triple in their name
    (`python_3_12_aarch64-apple-darwin`, sanitized variants with underscores,
    and rules_python's hyphenated `python_3_11_aarch64-apple-darwin`).
    Returns the matching PLATFORMS key, or None when the interpreter's origin
    is not recognizable (custom or non-hermetic toolchains).
    """
    if runtime == None or getattr(runtime, "interpreter", None) == None:
        return None
    short_path = runtime.interpreter.short_path
    repo = short_path.split("/")[1] if short_path.startswith("../") else short_path.split("/")[0]
    for triple in PLATFORMS:
        if triple in repo or triple.replace("-", "_") in repo:
            return triple
    return None

def _cross_decision(exec_triple, target_triple, has_native_build_toolchain):
    """Whether building on this execution platform would cross-compile.

    Identical exec and target interpreter triples prove exec == target, so a
    native build stays native even when the NATIVE_BUILD_TOOLCHAIN sentinel is
    not registered for the platform. When either identity is unrecognizable
    (custom interpreters), fall back to the sentinel's absence as the cross
    signal — the sentinel only resolves when exec and target platforms match.
    """
    if exec_triple and target_triple:
        return exec_triple != target_triple
    return not has_native_build_toolchain

def _cross_compile(ctx, eg_toolchains):
    """Cross decision plus the interpreter triples it was based on."""
    exec_tc = eg_toolchains[EXEC_TOOLS_TOOLCHAIN]
    py_tc = ctx.toolchains[PY_TOOLCHAIN]
    exec_triple = _interpreter_platform_triple(getattr(exec_tc, "exec_runtime", None) if exec_tc != None else None)
    target_triple = _interpreter_platform_triple(getattr(py_tc, "py3_runtime", None) if py_tc != None else None)
    cross = _cross_decision(exec_triple, target_triple, eg_toolchains[NATIVE_BUILD_TOOLCHAIN] != None)
    return cross, exec_triple, target_triple

# Exposed for the unit tests in tests/pep517_whl_test.bzl only.
cross_detection_test_util = struct(
    interpreter_platform_triple = _interpreter_platform_triple,
    cross_decision = _cross_decision,
)

def _vendor_dir(label, subdir):
    """The execroot-relative vendor directory derived from the target's label without flattening files."""
    parts = [p for p in (label.workspace_root, label.package, subdir.strip("/")) if p]
    return "/".join(parts) if parts else None

# Exposed for the unit tests in tests/pep517_whl_test.bzl only.
cross_identity_test_util = struct(
    derive_python_host_platform = _derive_python_host_platform,
    target_python_artifacts = _target_python_artifacts,
    vendor_dir = _vendor_dir,
)

def _pep517_native_whl(ctx, exec_group_rust_toolchain = None, exec_group_rust_host_toolchain = None):
    archive = ctx.file.src

    eg_toolchains = ctx.exec_groups[TARGET_EXEC_GROUP].toolchains
    cross, _exec_triple, _target_triple = _cross_compile(ctx, eg_toolchains)

    # A missing C++ toolchain must stay an explicit analysis error (it used
    # to be a resolution failure when the type was mandatory) — otherwise the
    # backend compiles with whatever ambient compiler the sandbox exposes,
    # or fails at execution time.
    cc_toolchain_raw = eg_toolchains[_CC_TOOLCHAIN_TYPE]
    if cc_toolchain_raw == None:
        if cross:
            fail(
                "{}: cross-compiling this sdist requires a C++ toolchain that ".format(ctx.label) +
                "can target the destination platform (e.g. the BCR llvm module); " +
                "none resolved for the current exec/target combination.",
            )
        fail(
            "{}: no C++ toolchain resolved for this native sdist build. ".format(ctx.label) +
            "Building native extensions requires a registered C++ toolchain " +
            "usable on the selected execution platform.",
        )

    wheel_file = ctx.actions.declare_file(ctx.label.name + ".whl")
    patch_args, patch_inputs = patch_args_and_inputs(ctx)

    env = common_env(ctx)
    extra_inputs, known_variables = _collect_toolchain_inputs_and_vars(
        ctx,
        exec_group_rust_toolchain = exec_group_rust_toolchain,
        exec_group_rust_host_toolchain = exec_group_rust_host_toolchain,
    )

    if "EXECROOT" in known_variables:
        fail("A toolchain listed in `toolchains` or `build_toolchains` exports the reserved `EXECROOT` make-variable.")
    known_variables["EXECROOT"] = _EXECROOT_MARKER

    cc_toolchain = cc_toolchain_raw
    if hasattr(cc_toolchain, "cc_provider_in_toolchain") and hasattr(cc_toolchain, "cc"):
        cc_toolchain = cc_toolchain.cc
    compiler = getattr(cc_toolchain, "compiler", None)
    msvc = compiler in _MSVC_COMPILERS

    # clang-cl takes the toolchain-flags path below; the helper then points
    # setuptools' MSVC compiler, which ignores CC, at the toolchain's tools.
    clang_cl = compiler == "clang-cl"

    cc_files, cc_tools, infer_cxx = _cc_toolchain_inputs_and_tools(ctx)
    if cc_files:
        extra_inputs.append(cc_files)
    known_variables.update({key: value for key, value in cc_tools.items() if key not in known_variables})

    # Listing a toolchain is enough for its well-known make-variables to reach
    # the helper: no `"CARGO": "$(CARGO)"` boilerplate, and the RULES_PY_*
    # names stay a contract between this rule and the helper. Explicit `env`
    # entries win.
    for make_var, env_key in _DERIVED_ENV.items():
        if make_var in known_variables and env_key not in ctx.attr.env:
            env[env_key] = known_variables[make_var]

    for k, v in ctx.attr.env.items():
        env[k] = ctx.expand_make_variables("env", v, known_variables)

    # cl.exe is found through PATH, and setuptools drives it without CC.
    for key, value in cc_tools.items():
        if key not in ctx.attr.env and not msvc:
            env[key] = value

    env.pop(_INFER_CXX_COMPANION, None)
    if "CXX" not in ctx.attr.env and cc_tools.get("CXX") and infer_cxx and not msvc:
        env[_INFER_CXX_COMPANION] = "1"

    cross_args = []
    cargo_args = []
    if ctx.attr.vendored_crates:
        extra_inputs.append(ctx.attr.vendored_crates[DefaultInfo].files)
        vendor_dir = _vendor_dir(ctx.attr.vendored_crates.label, ctx.attr.vendored_crates_dir)
        if vendor_dir:
            cargo_args = ["--cargo-vendor-dir", vendor_dir]
    if ctx.file.cargo_lock:
        extra_inputs.append(depset([ctx.file.cargo_lock]))
        cargo_args = cargo_args + ["--cargo-lock", ctx.file.cargo_lock.path]
        if ctx.attr.cargo_workspace_root:
            cargo_args = cargo_args + ["--cargo-workspace-root", ctx.attr.cargo_workspace_root]
    execution_requirements = {}

    # A hermetic C++ toolchain reaches its libc headers, crt objects and
    # runtime only through its action flags, so native builds need them too.
    # Native builds keep the backend's self-discovery when `env` replaces the
    # toolchain's compiler (its flags may not suit another driver) or the
    # provider has no feature configuration to derive flags from. cl.exe
    # takes no GNU-style flags: the MSVC branch below runs instead.
    native_toolchain_flags = (
        hasattr(cc_toolchain, "ar_executable") and
        "CC" not in ctx.attr.env and
        "CXX" not in ctx.attr.env
    )
    if msvc:
        if ctx.attr.cc_deps:
            fail(
                "{}: cc_deps is not supported with MSVC toolchains (cl.exe); ".format(ctx.label) +
                "cc_deps emits GNU-style compile/link flags and setuptools DIST_EXTRA_CONFIG " +
                "settings that cl.exe builds do not consume. Use `env` (`INCLUDE`/`LIB`) or " +
                "`pre_build_patches` instead.",
            )
        if cross:
            fail("{}: MSVC sdist builds need a Windows execution platform matching the target".format(ctx.label))
        msvc_layer = extract_msvc_layer(ctx, cc_toolchain)
        py_toolchain = ctx.toolchains[PY_TOOLCHAIN]
        runtime = getattr(py_toolchain, "py3_runtime", None) if py_toolchain != None else None
        artifacts = _windows_python_artifacts(runtime)
        if not artifacts.include_dir or not artifacts.lib_dir:
            fail("{}: the target interpreter has no include/pyconfig.h and libs/python3*.lib to build against".format(ctx.label))
        extra_inputs.append(depset(artifacts.include_files + artifacts.lib_files))

        interpreter_include = _EXECROOT_MARKER + "\\" + artifacts.include_dir.replace("/", "\\")
        interpreter_lib = _EXECROOT_MARKER + "\\" + artifacts.lib_dir.replace("/", "\\")

        # An explicit `env` entry comes first, so the package can shadow the
        # toolchain's directories without dropping them. With neither, the
        # inherited PATH stays.
        for key, entries in (
            ("PATH", [msvc_layer.path]),
            ("INCLUDE", [msvc_layer.include, interpreter_include]),
            ("LIB", [msvc_layer.lib, interpreter_lib]),
        ):
            package_entries = env[key] if key in ctx.attr.env else ""
            merged = _windows_path_list(package_entries, *entries)
            if merged:
                env[key] = merged
        cross_args = ["--msvc"]
    elif cross or native_toolchain_flags:
        cc_layer = extract_cc_layer(ctx, cc_toolchain)

        # Toolchain flags first, then any flags the package set via `env`
        # (uv.override_package): the package's -D/-std/feature-baseline
        # additions must survive, and trailing position lets them override.
        # Values inherited from the ambient shell env stay excluded — only
        # an explicit `env` entry merges.
        package_flag_lists = {}
        for key, toolchain_flags in (
            ("CFLAGS", cc_layer.cflags),
            ("CXXFLAGS", cc_layer.cxxflags),
            ("LDFLAGS", cc_layer.ldflags),
            ("LDSHAREDFLAGS", cc_layer.ldshared_flags),
        ):
            package_flags = env.get(key) if key in ctx.attr.env else None
            package_flag_lists[key] = [flag for flag in package_flags.split(" ") if flag] if package_flags else []
            if not toolchain_flags:
                continue
            env[key] = toolchain_flags + " " + package_flags if package_flags else toolchain_flags

        # The toolchain's env (Xcode's XCODE_VERSION_OVERRIDE and
        # APPLE_SDK_VERSION_OVERRIDE, from which Bazel sets DEVELOPER_DIR and
        # SDKROOT) overrides the default shell env; only an explicit `env`
        # entry wins over it.
        for key, value in cc_layer.action_env.items():
            if key not in ctx.attr.env:
                env[key] = value
        execution_requirements = cc_layer.execution_requirements
        if cc_layer.ccshared:
            env["CFLAGS"] = (env.get("CFLAGS", "") + " " + cc_layer.ccshared).strip()
            env["CXXFLAGS"] = (env.get("CXXFLAGS", "") + " " + cc_layer.ccshared).strip()

        if cc_layer.static_runtime_files:
            extra_inputs.append(cc_layer.static_runtime_files)
        if cc_layer.static_runtime_paths:
            env["RULES_PY_CXX_STATIC_RUNTIME"] = ":".join(cc_layer.static_runtime_paths)

        if not cross:
            cross_args = ["--toolchain-flags"]
            if clang_cl:
                # The toolchain's flags go to the helper unjoined: CL and
                # _LINK_ must quote a flag whose path has a space. Package
                # flags from `env` split on spaces, as backends split
                # CFLAGS.
                clang_cl_flags = ctx.actions.declare_file(ctx.label.name + ".clang_cl_flags.json")
                ctx.actions.write(clang_cl_flags, json.encode({
                    "cflags": cc_layer.flag_lists.cflags + package_flag_lists["CFLAGS"],
                    "cxxflags": cc_layer.flag_lists.cxxflags + package_flag_lists["CXXFLAGS"],
                    "ldshared_flags": cc_layer.flag_lists.ldshared_flags + package_flag_lists["LDSHAREDFLAGS"],
                }))
                extra_inputs.append(depset([clang_cl_flags]))
                cross_args += ["--clang-cl-flags", clang_cl_flags.path]
        else:
            cross_args = [
                "--cross",
                "--target-os",
                cc_layer.target_os or "",
                "--target-cpu",
                cc_layer.target_cpu or "",
                "--target-libc",
                ctx.attr._platform_libc[BuildSettingInfo].value,
            ]

            py_toolchain = ctx.toolchains[PY_TOOLCHAIN]
            if py_toolchain != None:
                runtime = getattr(py_toolchain, "py3_runtime", None)
                if runtime:
                    artifacts = _target_python_artifacts(runtime)
                    if artifacts.sysconfig:
                        extra_inputs.append(depset([artifacts.sysconfig]))
                        env["RULES_PY_TARGET_SYSCONFIGDATA"] = artifacts.sysconfig.path
                    if artifacts.include_dir:
                        extra_inputs.append(depset(artifacts.include_files))
                        env["RULES_PY_TARGET_INCLUDE"] = artifacts.include_dir

            host_platform = _derive_python_host_platform(cc_layer.target_os, cc_layer.target_cpu)
            if host_platform:
                env["_PYTHON_HOST_PLATFORM"] = host_platform

    cc_deps_args, cc_deps_direct, cc_deps_transitive = cc_deps_args_and_inputs(ctx, _EXECROOT_MARKER)

    tool = ctx.attr.tool[DefaultInfo].files_to_run
    io_args = ctx.actions.args()
    io_args.add("--execroot-marker", _EXECROOT_MARKER)
    io_args.add(archive)
    io_args.add(wheel_file)

    ctx.actions.run(
        mnemonic = "PySdistNativeBuild",
        progress_message = "Native source compiling {} to a whl".format(archive.basename),
        executable = tool,
        toolchain = None,
        arguments = ctx.attr.args + [patch_args] + memory_args(ctx) + config_setting_args(ctx) + cross_args + cargo_args + cc_deps_args + [io_args],
        inputs = depset(
            [archive] + cc_deps_direct,
            transitive = [patch_inputs] + extra_inputs + cc_deps_transitive,
        ),
        tools = [tool],
        outputs = [wheel_file],
        env = env,
        execution_requirements = execution_requirements,
        exec_group = TARGET_EXEC_GROUP,
        resource_set = resource_set(ctx.attr),
    )

    return wheel_providers(wheel_file, ctx.attr.console_scripts)

PEP517_NATIVE_WHL_ATTRS = PEP517_WHL_ATTRS | {
    "build_toolchains": attr.label_list(
        cfg = reset_dep_group_transition,
        providers = [platform_common.TemplateVariableInfo],
        doc = "Like `toolchains`, but configured with the `dep_group` the " +
              "consuming target inherited rather than the one it set. Build " +
              "toolchains never select wheels, so this keeps them, and the " +
              "exec tools they build, out of a configuration per dependency " +
              "group. Generated sdist_build targets pass " +
              "`uv.override_package(toolchains = [...])` here.",
    ),
    "args": attr.string_list(),
    "cc_deps": attr.label_list(
        providers = [[CcInfo]],
        doc = "C++ libraries whose headers and static archives are made " +
              "available to the build backend. Each target's `CcInfo` " +
              "compilation context (include paths and defines) and linking " +
              "context (static archives and link flags) are flattened into a " +
              "params file consumed by the backend; execroot-relative paths " +
              "are anchored with an internal execroot marker so they survive " +
              "the backend changing into the unpacked source tree. Link flags " +
              "referencing files a dependency declares via " +
              "`additional_linker_inputs` are anchored the same way; a " +
              "relative path not declared there passes through verbatim and " +
              "will not resolve after the backend changes directory. Composes " +
              "additively with `env`. Only static (or PIC-static) archives " +
              "are supported; shared/dynamic, alwayslink, and MSVC cl.exe " +
              "builds fail at analysis time. Only the setuptools build " +
              "backend is supported; an sdist declaring any other " +
              "build-backend is rejected when the wheel is built.",
    ),
    "env": attr.string_dict(
        doc = "Environment variables to set on the build action. Values may " +
              "contain `$(VAR)` references to the configured C++ action tools " +
              "or make-variables exposed by any target in the rule's " +
              "`toolchains` or `build_toolchains` attribute (via " +
              "`TemplateVariableInfo`). Prefix an " +
              "execroot-relative path with " +
              "`$(EXECROOT)/` so it remains valid after the backend changes into " +
              "the unpacked source tree. Omit CC/CXX/AR/LD/STRIP to use the " +
              "configured C++ action tools; while CC and CXX are omitted, " +
              "the toolchain's compile and link flags are passed too.",
    ),
    "cargo_lock": attr.label(
        allow_single_file = True,
        doc = "Cargo.lock placed at the sdist's Cargo workspace root before the build, replacing the sdist's own if any.",
    ),
    "cargo_workspace_root": attr.string(
        default = "",
        doc = "Worktree-relative Cargo workspace root directory resolved by the configure tool, where `cargo_lock` is placed.",
    ),
    "vendored_crates": attr.label(
        allow_files = True,
        doc = "A cargo vendor directory (one subdirectory per crate, each with its " +
              "`.cargo-checksum.json`), as sdist_build materializes it from the sdist's " +
              "Cargo.lock. The build runs cargo offline against it.",
    ),
    "vendored_crates_dir": attr.string(
        default = "vendor",
        doc = "Package-relative path of the cargo vendor directory exposed by `vendored_crates`.",
    ),
    "_platform_libc": attr.label(
        default = "//uv/private/constraints/platform/flags:platform_libc",
        doc = "Read in cross mode to pick the rust target triple (gnu vs musl).",
    ),
} | CC_LAYER_ATTRS

# The exec-group toolchain types a native build resolves. Shared verbatim by
# make_rust_native_whl_rule() so its instances also resolve the Rust toolchain
# inside this group: Bazel resolves each execution group independently, so a
# Rust selection made outside it (target-configured label, or a `cfg = "exec"`
# proxy against the default group) can supply cargo/rustc or the host std for
# a different execution platform than the one running the wheel action.
TARGET_EXEC_GROUP_TYPES = [
    PY_TOOLCHAIN,
    config_common.toolchain_type(EXEC_TOOLS_TOOLCHAIN, mandatory = False),
    config_common.toolchain_type(NATIVE_BUILD_TOOLCHAIN, mandatory = False),
    # Optional for the same reason: on a cross target no C++
    # toolchain may resolve, and the rule's own error must win
    # over a resolution failure.
    config_common.toolchain_type(_CC_TOOLCHAIN_TYPE, mandatory = False),
]

pep517_native_whl = rule(
    implementation = _pep517_native_whl,
    doc = """PEP 517 sdist to platform-specific whl build rule.

Consumes a sdist artifact and performs a build of that artifact with the
specified Python dependencies under the configured Python toolchain to produce a
platform-specific bdist we can subsequently install or deploy.

Extra toolchains the build action depends on are passed via `build_toolchains`
or the standard `toolchains` attribute and each target's `DefaultInfo.files`,
`ToolchainInfo.all_files`, and `TemplateVariableInfo.variables` are forwarded to
the action. The `env` attribute maps environment variable names to strings that
may reference `$(VAR)` make-variables sourced from those toolchains. This
mirrors the pattern used by `rules_rust`'s `cargo_build_script`.

The build is guaranteed to occur on an execution platform matching the
constraints of the target platform.

""",
    attrs = PEP517_NATIVE_WHL_ATTRS,
    fragments = ["cpp"],
    toolchains = [
        # Target-configured interpreter, read only for its platform triple in
        # the cross detection; optional so unresolvable targets surface the
        # rule's own error instead of a toolchain-resolution one.
        config_common.toolchain_type(PY_TOOLCHAIN, mandatory = False),
    ],
    exec_groups = {
        # Cross detection inputs: NATIVE_BUILD_TOOLCHAIN has matching
        # exec_compatible_with and target_compatible_with, so it resolves
        # exactly when the exec and target platforms match — optional, its
        # absence is a cross signal, not a resolution error. The exec- and
        # target-configured interpreters' platform triples refine that signal
        # (see _cross_decision); a cross decision switches the action into
        # cross mode (cc_layer extraction + target-identity env) instead of
        # failing.
        TARGET_EXEC_GROUP: exec_group(
            toolchains = TARGET_EXEC_GROUP_TYPES,
        ),
    },
)

# Exported for make_rust_native_whl_rule(): instances of that factory run this
# implementation with the Rust toolchain resolved inside TARGET_EXEC_GROUP.
pep517_native_whl_impl = _pep517_native_whl
