"""
Repository rule backing sdist_build repos.

Consumes a given src (.tar.gz or other artifact) and deps. Runs a configure
tool to inspect the archive, then generates a BUILD.bazel that uses the
appropriate backend-specific build rule (e.g. pep517_whl, maturin_whl).
"""

load("//uv/private:normalize_name.bzl", "normalize_name")
load("//uv/private/extension:graph_utils.bzl", "exclude_build_dep", "reachable_build_deps")
load("//uv/private/uv_project:build_deps.bzl", "write_build_deps")
load(":attrs.bzl", "validate_build_attrs")

# --- Configure tool invocation ---

def _write_context_file(repository_ctx, available_deps):
    """Write the context JSON file that the configure tool reads.

    See //uv/private/sdist_configure:defs.bzl for the schema.
    """
    context = {
        "src": str(repository_ctx.attr.src),
        "version": repository_ctx.attr.version,
        "deps": [str(d) for d in repository_ctx.attr.deps],
        "available_deps": available_deps,
    }
    if repository_ctx.attr.cargo_lock:
        # path(label) stopped watching the file in Bazel 9, and the configure
        # tool reads it through the context JSON, which Bazel cannot see.
        # Without this watch, `:cargo_lock` regenerating the file in place
        # leaves these vendored crates stale while the wheel action receives
        # the new lock.
        repository_ctx.watch(repository_ctx.attr.cargo_lock)

        # A user-supplied lock replaces whatever the sdist ships (usually nothing).
        context["cargo_lock"] = str(repository_ctx.path(repository_ctx.attr.cargo_lock))

    context_path = repository_ctx.path("_configure_context.json")
    repository_ctx.file("_configure_context.json", content = json.encode(context))
    return context_path

def _check_configure_result(repo_name, return_code, stderr, has_cargo_lock):
    """Error message when a configure tool failure must abort repository generation, or None.

    Exit code 2 signals a hard configuration/input error (e.g. malformed
    Cargo.lock or unrepresentable workspace layout) and always fails. When the
    user explicitly declared a `cargo_lock`, any non-zero exit also fails so
    the override is never silently dropped.
    """
    if return_code == 0:
        return None
    if return_code == 2 or has_cargo_lock:
        detail = stderr.strip() if stderr else "(no stderr)"
        return "sdist configure tool failed for {} (exit {}): {}".format(
            repo_name,
            return_code,
            detail,
        )
    return None

def _run_configure_tool(repository_ctx, archive_path, available_deps):
    """Run the sdist configure tool and return its parsed JSON output.

    See //uv/private/sdist_configure:defs.bzl for the tool contract.

    Returns a dict on success, fails on hard configuration errors or any
    failure with an explicit `cargo_lock`, and returns None on soft fallback.
    """
    configure_command = repository_ctx.attr.configure_command

    if not configure_command:
        return None

    context_path = _write_context_file(repository_ctx, available_deps)

    cmd = []
    for arg in configure_command:
        loc_start = "$(location "
        if arg.startswith(loc_start):
            close = arg.rfind(")")
            label = Label(arg[len(loc_start):close])
            repository_ctx.watch(label)
            cmd.append(str(repository_ctx.path(label)) + arg[close + 1:])
        else:
            cmd.append(arg)
    cmd.extend([str(archive_path), str(context_path)])

    repository_ctx.watch(archive_path)
    result = repository_ctx.execute(cmd, timeout = 30)
    repository_ctx.delete(context_path)
    if result.return_code != 0:
        err = _check_configure_result(
            repository_ctx.name,
            result.return_code,
            result.stderr,
            repository_ctx.attr.cargo_lock != None,
        )
        if err:
            fail(err)
        if repository_ctx.getenv("RULES_PY_UV_VERBOSE", ""):
            # buildifier: disable=print
            print("WARNING: sdist configure tool failed for {} (exit {}): {}".format(
                repository_ctx.name,
                result.return_code,
                result.stderr,
            ))
        return None

    return json.decode(result.stdout)

# --- Dep resolution ---

def _resolve_extra_deps(repository_ctx, inspection, available_deps):
    """Resolve extra_deps from the configure tool output into label strings.

    Returns a list of label strings. Calls fail() if a dep cannot be resolved.
    """
    if not inspection:
        return []
    extra_dep_names = inspection.get("extra_deps", [])
    if not extra_dep_names:
        return []

    resolved = []
    unresolvable = []
    for name in extra_dep_names:
        normalized = normalize_name(name)
        label = available_deps.get(normalized)
        if label:
            resolved.append(label)
        else:
            unresolvable.append(normalized)

    if unresolvable:
        fail(
            ("sdist configure tool for {} reported build deps that are not in " +
             "the lockfile: {}. Add these packages to your lockfile or provide " +
             "them via uv.annotate_packages().").format(
                repository_ctx.name,
                ", ".join(unresolvable),
            ),
        )

    return resolved

# --- Archive path resolution ---

def _resolve_archive_path(repository_ctx):
    """Resolve the src label to an actual archive file path.

    The src label typically points at an http_file filegroup (e.g.
    @sdist__foo//file) whose default target is `:file`, a filegroup wrapping
    the downloaded archive. repository_ctx.path() on that label yields
    `<repo>/file/file` which doesn't exist on disk — the real archive is a
    sibling like `<repo>/file/foo-1.0.tar.gz`. We scan the parent directory
    for archive files.
    """
    src_path = repository_ctx.path(repository_ctx.attr.src)
    if src_path.exists:
        return src_path

    # src_path doesn't exist — it's likely `<pkg>/file` from a filegroup.
    # Scan the parent directory for an archive file.
    parent = src_path.dirname
    if parent.exists:
        for child in parent.readdir():
            name = child.basename
            if name in ("BUILD", "BUILD.bazel"):
                continue
            if name.endswith(".tar.gz") or name.endswith(".tar.bz2") or name.endswith(".tar.xz") or name.endswith(".zip") or name.endswith(".tar"):
                return child

    if repository_ctx.getenv("RULES_PY_UV_VERBOSE", ""):
        # buildifier: disable=print
        print("WARNING: Could not resolve archive path from src label for {}".format(
            repository_ctx.name,
        ))
    return None

# --- Repository rule implementation ---

def _env_attr(env):
    """Renders the generated rule call's `env` attribute, or "" when unset."""
    if not env:
        return ""

    # repr() on both sides: user-supplied keys and values (a CFLAGS with quotes,
    # a Windows path) must survive into the BUILD as valid Starlark literals.
    lines = ["        {}: {},".format(repr(key), repr(env[key])) for key in sorted(env)]
    return "\n    env = {{\n{}\n    }},".format("\n".join(lines))

def _config_settings_attr(config_settings):
    """Renders the generated rule call's `config_settings` attribute, or "" when unset."""
    if not config_settings:
        return ""

    # repr() on both sides: keys are backend-defined free-form strings, so a
    # quote or backslash in one must survive as a valid Starlark literal.
    lines = ["        {}: {},".format(repr(key), repr(config_settings[key])) for key in sorted(config_settings)]
    return "\n    config_settings = {{\n{}\n    }},".format("\n".join(lines))

_REQUIREMENT_NAME_CHARS = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-"

def _normalize_requirement(requirement):
    """PEP 508 requirement -> normalized project name (extras, specifiers and markers dropped)."""
    name = ""
    for ch in requirement.strip().elems():
        if ch not in _REQUIREMENT_NAME_CHARS:
            break
        name += ch
    return name.lower().replace("_", "-").replace(".", "-")

def _is_rust_build(inspection):
    """maturin backend, or a setuptools backend with setuptools-rust among its declared build requirements.

    Declared means pyproject `[build-system].requires`, setup.cfg or setup.py
    `setup_requires`. The configure tool also *infers* setuptools-rust from
    stray `.rs` files, and that guess only injects the package into the build
    venv: zstandard ships an optional Rust extension it never builds by
    default, and numpy vendors meson's test suite, `.rs` files included.
    Neither is a Rust build, so neither gets the toolchain.
    """
    if not inspection:
        return False
    backend = inspection.get("build_backend")
    if backend == "maturin":
        return True
    if backend not in (None, "setuptools.build_meta", "setuptools.build_meta:__legacy__"):
        return False
    return "setuptools-rust" in [_normalize_requirement(r) for r in inspection.get("build_requires", [])]

_CARGO_LOCK_LOAD = "\nload(\"@rules_py//uv/private/pep517_whl:cargo_lock.bzl\", \"cargo_lock_generator\")"

_CRATES_IO_SOURCE = "registry+https://github.com/rust-lang/crates.io-index"

def _crate_url(name, version):
    return "https://static.crates.io/crates/{name}/{name}-{version}.crate".format(name = name, version = version)

def _unsupported_crate_sources(crates):
    """Crates that cannot be vendored hermetically: anything not on crates.io."""
    return ["{}@{} ({})".format(c["name"], c["version"], c["source"]) for c in crates if c.get("source") != _CRATES_IO_SOURCE or not c.get("checksum")]

def _vendor_crates(repository_ctx, crates):
    """Materialize a Cargo.lock's crates.io dependencies as a cargo vendor directory.

    Cargo otherwise downloads them inside the build action, which needs
    network in the sandbox and cannot work under remote execution. Bazel's
    downloader fetches each crate with the checksum the lock records, so the
    build is as pinned as the lock is; the per-crate `.cargo-checksum.json`
    is what cargo's `vendored-sources` replacement requires.
    """
    unsupported = _unsupported_crate_sources(crates)
    if unsupported:
        fail("sdist_build for '{}': cannot vendor crates that are not on crates.io with a checksum: {}. Provide a Cargo.lock that pins them to crates.io.".format(
            repository_ctx.name,
            ", ".join(unsupported),
        ))
    repository_ctx.report_progress("Vendoring {} crates for {}".format(len(crates), repository_ctx.name))
    downloads = []
    for crate in crates:
        # .crate files are gzipped tarballs; extract() picks the format from the name.
        archive = "_crates/{}-{}.tar.gz".format(crate["name"], crate["version"])
        token = repository_ctx.download(
            url = _crate_url(crate["name"], crate["version"]),
            output = archive,
            sha256 = crate["checksum"],
            block = False,
        )
        downloads.append((token, crate, archive))
    for token, crate, archive in downloads:
        token.wait()
        crate_dir = "vendor/{}-{}".format(crate["name"], crate["version"])
        repository_ctx.extract(archive, output = crate_dir, stripPrefix = "{}-{}".format(crate["name"], crate["version"]))
        repository_ctx.file(crate_dir + "/.cargo-checksum.json", json.encode({"package": crate["checksum"], "files": {}}))
    repository_ctx.delete("_crates")

_VENDORED_CRATES_TARGET = """
filegroup(
    name = "vendored_crates",
    srcs = glob(["vendor/**"]),
)
"""

def _cargo_lock_attr(label, workspace_root_rel = ""):
    """Renders the generated rule call's `cargo_lock` (and optional `cargo_workspace_root`) attributes."""
    rendered = "\n    cargo_lock = {},".format(repr(label))
    if workspace_root_rel:
        rendered += "\n    cargo_workspace_root = {},".format(repr(workspace_root_rel))
    return rendered

_VENDORED_CRATES_ATTR = "\n    vendored_crates = \":vendored_crates\","

def _missing_rust_toolchain(repo_name, rust_toolchain, inspection, toolchains):
    """The error for a Rust sdist in a project that declares no Rust toolchain, or None.

    Without one, cargo or maturin fail deep inside the build action with no
    hint of the cause. Explicit `uv.override_package(toolchains = [...])`
    entries are trusted: they are the escape hatch for wiring a toolchain by
    hand, and the rule cannot tell a Rust toolchain from any other.
    """
    if rust_toolchain or toolchains or not _is_rust_build(inspection):
        return None
    if inspection.get("build_backend") == "maturin":
        reason = "its build backend is maturin"
    else:
        reason = "setuptools-rust is among its declared build requirements"
    return ("sdist_build for '{}': this sdist builds Rust ({}) but the project declares no Rust toolchain. " +
            "Declare `uv.rust_toolchain(toolchain = \"@rules_rust//rust/toolchain:current_rust_toolchain\")`, " +
            "or wire one by hand with `uv.override_package(toolchains = [...])`.").format(repo_name, reason)

_RUST_NATIVE_WHL_BZL = """\
# Generated by aspect_rules_py: pep517_native_whl with the project's Rust toolchain resolved in the wheel action's execution group.
load("@rules_py//uv/private/pep517_whl:rust_native_whl.bzl", "make_rust_native_whl_rule")

pep517_rust_native_whl = make_rust_native_whl_rule(
    Label("{rust_toolchain_type}"),
    Label("{rust_toolchain}"),
)
"""

def _cargo_lock_wiring(repo_name, crates, cargo_lock, rust_wired, is_native = True, workspace_root_rel = ""):
    """Decide crate vendoring, cargo_lock forwarding, warnings, and errors.

    Preserves the three-state lock result across the repo boundary:
    `crates == None` (no lock), `crates == []` (valid workspace-only lock with
    no external registry crates), and non-empty `crates` (external crates to
    vendor). An explicitly declared `cargo_lock` is either forwarded to the
    build action or rejected with an actionable error, including for
    pure-Python builds.
    """
    if not is_native:
        if cargo_lock != None:
            return struct(
                vendor = False,
                cargo_lock_attr = "",
                warning = None,
                error = (
                    "sdist_build for '{}': `cargo_lock` was declared ({}) but this sdist is configured as pure-Python (not native). " +
                    "Remove `cargo_lock` or configure this source distribution as native."
                ).format(repo_name, cargo_lock),
            )
        return struct(vendor = False, cargo_lock_attr = "", warning = None, error = None)

    if not rust_wired:
        if cargo_lock != None:
            return struct(
                vendor = False,
                cargo_lock_attr = "",
                warning = None,
                error = (
                    "sdist_build for '{}': `cargo_lock` was declared ({}) but this sdist is not wired for a Rust build. " +
                    "Verify that a `uv.rust_toolchain()` covers the project and the sdist declares maturin or setuptools-rust, or remove `cargo_lock`."
                ).format(repo_name, cargo_lock),
            )
        return struct(vendor = False, cargo_lock_attr = "", warning = None, error = None)

    if crates == None:
        if cargo_lock != None:
            return struct(
                vendor = False,
                cargo_lock_attr = "",
                warning = None,
                error = (
                    "sdist_build for '{}': `cargo_lock` was declared ({}) but the configure tool produced no Cargo dependency graph. " +
                    "Ensure the configure tool parses the lock file or remove `cargo_lock`."
                ).format(repo_name, cargo_lock),
            )
        return struct(
            vendor = False,
            cargo_lock_attr = "",
            warning = (
                "WARNING: {name} builds Rust but its sdist ships no Cargo.lock; cargo will fetch crates during the build. " +
                "Generate one with `bazel run @@{name}//:cargo_lock` and declare it with `uv.override_package(cargo_lock = ...)` to make the build hermetic."
            ).format(name = repo_name),
            error = None,
        )

    lock_attr = _cargo_lock_attr(str(cargo_lock), workspace_root_rel = workspace_root_rel) if cargo_lock != None else ""
    return struct(
        vendor = bool(crates),
        cargo_lock_attr = lock_attr,
        warning = None,
        error = None,
    )

def _patch_target_basename(header_line):
    path_part = header_line[4:].strip().split("\t", 1)[0].split(" ", 1)[0]
    return path_part.rsplit("/", 1)[-1]

def _toml_key_name(line):
    if "=" not in line:
        return ""
    return line.split("=", 1)[0].strip()

def _pre_build_patch_cargo_layout_error(repo_name, patches):
    """Early repository-time check rejecting pre_build_patches that alter Cargo layout.

    Manifest and Cargo workspace identity are resolved once from the sdist
    during repository generation without running `patch`. This check catches
    patches editing `[tool.maturin] manifest-path`, `[tool.setuptools-rust]`
    entries, `[workspace]` headers, `members`/`exclude`/`default-members`
    inside a `[workspace]` section, or `package.workspace = ...`. At build
    time, `build_helper.py` also verifies the post-patch workspace root with
    `cargo locate-project --workspace` as the authoritative check.
    """
    for label, content in patches:
        current_file = ""
        current_section = ""
        for line in content.splitlines():
            if line.startswith("+++ "):
                current_file = _patch_target_basename(line)
                current_section = ""
                continue
            if line.startswith("--- "):
                if not current_file:
                    current_file = _patch_target_basename(line)
                continue
            if line.startswith("@@"):
                parts = line.split("@@", 2)
                hunk_ctx = parts[2].strip() if len(parts) == 3 else ""
                if hunk_ctx.startswith("["):
                    current_section = hunk_ctx
                continue
            if not line:
                continue
            prefix = line[0]
            body = line[1:].strip() if prefix in (" ", "+", "-") else line.strip()
            if prefix == " " and body.startswith("["):
                current_section = body
                continue
            if prefix not in ("+", "-"):
                continue
            if body.startswith("["):
                current_section = body
            if current_file == "pyproject.toml":
                key = _toml_key_name(body)
                if (
                    "manifest-path" in body or
                    "tool.setuptools-rust" in body or
                    ("tool.setuptools-rust" in current_section and key == "path")
                ):
                    return (
                        "sdist_build for '{}': pre_build_patch {} modifies Cargo manifest selection in pyproject.toml ({}). " +
                        "Cargo manifest and workspace identity are derived before patches are applied; patching `manifest-path` or `[tool.setuptools-rust]` is not supported."
                    ).format(repo_name, label, body)
            elif current_file == "Cargo.toml":
                key = _toml_key_name(body)
                if (
                    body.startswith("[workspace") or
                    (current_section.startswith("[workspace") and key in ("members", "exclude", "default-members")) or
                    key == "workspace"
                ):
                    return (
                        "sdist_build for '{}': pre_build_patch {} modifies Cargo workspace membership in Cargo.toml ({}). " +
                        "Cargo manifest and workspace identity are derived before patches are applied; patching `[workspace]` is not supported."
                    ).format(repo_name, label, body)
    return None

def _missing_rust_toolchain_type(repo_name, rust_toolchain, rust_toolchain_type):
    """The error when `rust_toolchain` is set without `rust_toolchain_type`, or None."""
    if rust_toolchain != None and rust_toolchain_type == None:
        return "sdist_build for '{}': `rust_toolchain` ({}) requires `rust_toolchain_type`.".format(
            repo_name,
            rust_toolchain,
        )
    return None

def _lock_output(cargo_lock):
    """Workspace-relative path of a `uv.override_package(cargo_lock = ...)` label, or "".

    The generator regenerates a declared lock in place; a lock in another
    repository cannot be written to, so it falls back to the default name.
    """
    if cargo_lock == None or getattr(cargo_lock, "repo_name", cargo_lock.workspace_name):
        return ""
    return cargo_lock.package + "/" + cargo_lock.name if cargo_lock.package else cargo_lock.name

def _rust_wiring(rust_toolchain, inspection, toolchains, src = "", lock_output = "", pre_build_patches = [], pre_build_patch_strip = 1, rust_toolchain_type = None):
    """The generated BUILD's Rust wiring for the project's `rust_toolchain`.

    The configure tool already detected the build backend and its declared
    requirements, so a Rust-based build (maturin, or setuptools with
    setuptools-rust) instantiates `pep517_rust_native_whl`, which resolves
    cargo, rustc, target std, and host std inside TARGET_EXEC_GROUP as one
    selection. The same toolchain drives a `:cargo_lock` target that
    `bazel run` uses to write the sdist's Cargo.lock into the workspace.

    Args:
        rust_toolchain: The `uv.rust_toolchain()` that applies to the project, as a Label, or None.
        inspection: The configure tool's JSON, or None.
        toolchains: Extra toolchain labels from `uv.override_package`.
        src: The sdist label string, for the `:cargo_lock` target.
        lock_output: Workspace-relative path the `:cargo_lock` target writes by default, or "" for its own default.
        pre_build_patches: Patch labels forwarded to `:cargo_lock`.
        pre_build_patch_strip: Strip count forwarded to `:cargo_lock`.
        rust_toolchain_type: Explicit `rust_toolchain_type` Label.

    Returns:
        struct(load_stmt, target, toolchains, rule_name, rust_bzl): the
        `load()` line and `cargo_lock_generator(...)` target to splice into
        the BUILD (both "" when not wired), the forwarded `toolchains` list,
        the BUILD rule name to instantiate, and the content of the generated
        `rust_native_whl.bzl` ("" when the plain rule applies).
    """
    if not (rust_toolchain and _is_rust_build(inspection)):
        return struct(load_stmt = "", target = "", toolchains = list(toolchains), rule_name = None, rust_bzl = "")
    workspace_root = inspection.get("cargo_workspace_root") or "" if inspection else ""
    target = """
cargo_lock_generator(
    name = "cargo_lock",{output}
    manifest = {manifest},{workspace_root}
    rust_toolchain = {toolchain},
    sdist = {src},{patches}
)
""".format(
        toolchain = repr(str(rust_toolchain)),
        src = repr(src),
        output = "\n    output = {},".format(repr(lock_output)) if lock_output else "",
        manifest = repr(inspection.get("cargo_manifest") or "") if inspection else "",
        workspace_root = "\n    workspace_root = {},".format(repr(workspace_root)) if workspace_root else "",
        patches = "\n    pre_build_patches = {},\n    pre_build_patch_strip = {},".format(
            repr([str(it) for it in pre_build_patches]),
            pre_build_patch_strip,
        ) if pre_build_patches else "",
    )
    return struct(
        load_stmt = _CARGO_LOCK_LOAD,
        target = target,
        toolchains = list(toolchains),
        rule_name = "pep517_rust_native_whl",
        rust_bzl = _RUST_NATIVE_WHL_BZL.format(
            rust_toolchain_type = rust_toolchain_type,
            rust_toolchain = rust_toolchain,
        ),
    )

def _is_reproducible(configure_command, inspection):
    """Whether this sdist_build repo is safe for Bazel's repo contents cache.

    Without a configure tool the generated BUILD depends only on declared
    inputs. With a tool, reproducibility is opt-in via `"reproducible": true`
    in its JSON output; any tool failure, omission, or non-true value stays
    non-reproducible.
    """
    if not configure_command:
        return True
    if inspection == None:
        return False
    value = inspection.get("reproducible")
    return type(value) == "bool" and value

def _sdist_build_impl(repository_ctx):
    """Prepares a repository for building a wheel from a source distribution (sdist).

    A configure tool inspects the sdist archive and returns `is_native` +
    `extra_deps`, used to generate the build file with the appropriate rule
    and resolved dependencies. An explicit `is_native` annotation overrides
    the tool's detection.

    See //uv/private/sdist_configure:defs.bzl for the tool contract.

    Args:
        repository_ctx: The repository context.
    """

    available_deps = json.decode(repository_ctx.read(repository_ctx.attr.available_deps_file))
    build_deps = None
    packages = {}
    graph = {}
    if repository_ctx.attr.build_deps_file:
        if not repository_ctx.attr.package_install:
            fail("build_deps_file requires the package_install label of the package being built")
        build_deps = json.decode(repository_ctx.read(repository_ctx.attr.build_deps_file))
        packages, graph = exclude_build_dep(
            build_deps["packages"],
            build_deps["scc_graph"],
            repository_ctx.attr.package_install,
        )
    without_self = {
        name: "@{}//private/build_deps:{}".format(repository_ctx.original_name, name)
        for name in packages
    }
    available_deps.update(without_self)
    is_native_override = repository_ctx.attr.is_native
    archive_path = _resolve_archive_path(repository_ctx)
    inspection = _run_configure_tool(repository_ctx, archive_path, available_deps) if archive_path else None

    if is_native_override == "auto":
        if inspection != None:
            is_native = inspection["is_native"]
            if is_native and repository_ctx.getenv("RULES_PY_UV_VERBOSE", ""):
                # buildifier: disable=print
                print("Detected native sources in {}: {} file(s)".format(
                    repository_ctx.name,
                    len(inspection.get("native_files", [])),
                ))
        else:
            # No tool or tool failed — assume pure-Python. sdist_build
            # validates -none-any so a wrong guess fails loudly at build time.
            if repository_ctx.getenv("RULES_PY_UV_VERBOSE", ""):
                # buildifier: disable=print
                print("WARNING: Could not inspect sdist for {}; assuming pure-Python".format(
                    repository_ctx.name,
                ))
            is_native = False
    else:
        is_native = is_native_override == "true"

    if not is_native:
        validate_build_attrs(
            console_scripts = None,
            resource_set = repository_ctx.attr.resource_set,
            env = repository_ctx.attr.extra_env,
            config_settings = repository_ctx.attr.config_settings,
            error = "sdist_build for '{}': the generated pure-Python `pep517_whl(...)` call cannot apply these native-build attributes: {{}}. Remove them, or configure this source distribution as native.".format(repository_ctx.name),
            monitor_memory = repository_ctx.attr.monitor_memory,
            pre_build_patches = repository_ctx.attr.pre_build_patches,
            pre_build_patch_strip = repository_ctx.attr.pre_build_patch_strip,
            cargo_lock = repository_ctx.attr.cargo_lock,
            supported = [
                "config_settings",
                "monitor_memory",
                "pre_build_patches",
                "pre_build_patch_strip",
                "resource_set",
            ],
            toolchains = repository_ctx.attr.extra_toolchains,
            cc_deps = repository_ctx.attr.extra_cc_deps,
        )

    # Resolve additional deps discovered by the configure tool
    extra_dep_labels = _resolve_extra_deps(repository_ctx, inspection, available_deps)
    omitted_from = sorted({
        normalize_name(name): True
        for name in inspection.get("extra_deps", [])
        if normalize_name(name) in without_self
    }) if inspection else []
    if omitted_from:
        # Only a materialized sdist knows which requirements it needs. Keep
        # their copied closure local, including otherwise-private SCC targets.
        selected_packages = {name: packages[name] for name in omitted_from}
        local_graph = dict(build_deps["scc_graph"])
        local_graph.update(graph)
        write_build_deps(
            repository_ctx,
            selected_packages,
            reachable_build_deps(selected_packages, local_graph),
        )

        if repository_ctx.getenv("RULES_PY_UV_VERBOSE", ""):
            # buildifier: disable=print
            print("WARNING: {} omits the package being built from the transitive runtime dependencies of discovered build requirements: {}. This avoids a potential bootstrap cycle, but the backend may still need the omitted package. Direct and explicit build requirements are unchanged.".format(
                repository_ctx.name,
                ", ".join(omitted_from),
            ))

    # TODO: When the configure tool didn't run or failed, we may want to
    # conservatively add setuptools + wheel as fallback build deps. For now
    # we rely on the configure tool succeeding.

    # Merge explicit deps with auto-discovered deps
    all_deps = [str(d) for d in repository_ctx.attr.deps] + extra_dep_labels

    monitor_memory_attr = ""
    if repository_ctx.attr.monitor_memory:
        all_deps = [
            "@rules_py//uv/private/pep517_whl/tools:tools",
        ] + all_deps
        monitor_memory_attr = "\n    monitor_memory = True,"

    pre_build_patches = repository_ctx.attr.pre_build_patches
    patch_attrs = ""
    if pre_build_patches:
        patch_attrs = """
    pre_build_patches = {patches},
    pre_build_patch_strip = {strip},""".format(
            patches = repr([str(it) for it in pre_build_patches]),
            strip = repository_ctx.attr.pre_build_patch_strip,
        )

    # pep517_native_whl selects the C++ action tools directly; legacy CC,
    # AR, LD, and STRIP make variables can be synthetic. Only forward explicit
    # toolchains/env for JDK, Rust, and other package-specific overrides.
    toolchain_attrs = ""
    rust_layer_load = ""
    rust_layer_target = ""
    vendored_crates_target = ""
    vendored_crates_attr = ""
    rust_wired = False
    cc_deps_attr = ""
    if is_native:
        toolchains = list(repository_ctx.attr.extra_toolchains)
        extra_env = repository_ctx.attr.extra_env
        rust_toolchain = repository_ctx.attr.rust_toolchain
        rust_toolchain_type = repository_ctx.attr.rust_toolchain_type
        missing = _missing_rust_toolchain(repository_ctx.name, rust_toolchain, inspection, toolchains)
        if missing:
            fail(missing)
        missing_type = _missing_rust_toolchain_type(repository_ctx.name, rust_toolchain, rust_toolchain_type)
        if missing_type:
            fail(missing_type)
        rust = _rust_wiring(
            rust_toolchain,
            inspection,
            toolchains,
            src = str(repository_ctx.attr.src),
            lock_output = _lock_output(repository_ctx.attr.cargo_lock),
            pre_build_patches = repository_ctx.attr.pre_build_patches,
            pre_build_patch_strip = repository_ctx.attr.pre_build_patch_strip,
            rust_toolchain_type = rust_toolchain_type,
        )
        rust_layer_load = rust.load_stmt
        rust_layer_target = rust.target
        toolchains = rust.toolchains
        rust_wired = rust.load_stmt != ""
        if rust_wired and pre_build_patches:
            patch_err = _pre_build_patch_cargo_layout_error(
                repository_ctx.name,
                [(str(p), repository_ctx.read(p)) for p in pre_build_patches],
            )
            if patch_err:
                fail(patch_err)
        if rust.rust_bzl:
            repository_ctx.file("rust_native_whl.bzl", content = rust.rust_bzl)
        cc_deps = repository_ctx.attr.extra_cc_deps
        if toolchains:
            toolchain_attrs = """
    build_toolchains = [
{toolchains}
    ],""".format(
                toolchains = "\n".join(["        {},".format(repr(t)) for t in toolchains]),
            )
        toolchain_attrs += _env_attr(extra_env)
        if cc_deps:
            cc_deps_attr = """
    cc_deps = [
{cc_deps}
    ],""".format(
                cc_deps = "\n".join(["        {},".format(repr(d)) for d in cc_deps]),
            )

    crates = inspection.get("cargo_crates") if (is_native and inspection) else None
    workspace_root_rel = inspection.get("cargo_workspace_root_rel", "") if (is_native and inspection) else ""
    lock_wiring = _cargo_lock_wiring(
        repository_ctx.name,
        crates,
        repository_ctx.attr.cargo_lock,
        rust_wired,
        is_native = is_native,
        workspace_root_rel = workspace_root_rel,
    )
    if lock_wiring.error:
        fail(lock_wiring.error)
    if lock_wiring.vendor:
        _vendor_crates(repository_ctx, crates)
        vendored_crates_target = _VENDORED_CRATES_TARGET
        vendored_crates_attr = _VENDORED_CRATES_ATTR
    if lock_wiring.cargo_lock_attr:
        vendored_crates_attr += lock_wiring.cargo_lock_attr
    if lock_wiring.warning:
        # buildifier: disable=print
        print(lock_wiring.warning)

    resource_set_attr = ""
    if repository_ctx.attr.resource_set != "default":
        resource_set_attr = "\n    resource_set = \"{}\",".format(repository_ctx.attr.resource_set)

    console_scripts_attr = ""
    if inspection and inspection.get("console_scripts"):
        console_scripts_attr = "\n    console_scripts = {},".format(repr(inspection["console_scripts"]))
    config_settings_attr = _config_settings_attr(repository_ctx.attr.config_settings)

    # Leave args unset: the pure rule validates anyarch wheels by default,
    # while the native rule defaults to no validation.
    # Native-rule repos route the frontend through pep517_frontend, which
    # resets the platform_libc/platform_version flags to the host's inside
    # the exec configuration. One edge for every mode: the reset keeps the
    # frontend's own dependency resolution consistent under any target
    # configuration (a plain exec edge carries the target's flags, which can
    # make its venv's wheel selection unsatisfiable — or cyclic — under a
    # cross transition).
    frontend_load = ""
    frontend_target = ""
    tool = ":build_tool"
    if is_native:
        frontend_load = "\nload(\"@rules_py//uv/private/pep517_whl:frontend.bzl\", \"pep517_frontend\")"
        frontend_target = """
pep517_frontend(
    name = "frontend",
    actual = ":build_tool",
)
"""
        tool = ":frontend"

    if is_native and rust_wired:
        # The generated .bzl pins the project's rust_toolchain_type into the
        # wheel action's execution group; the plain rule would silently keep
        # resolving Rust against the default one.
        rule_name = "pep517_rust_native_whl"
        rule_load = "load(\":rust_native_whl.bzl\", \"pep517_rust_native_whl\")"
    elif is_native:
        rule_name = "pep517_native_whl"
        rule_load = "load(\"@rules_py//uv/private/pep517_whl:pep517_native_whl.bzl\", \"pep517_native_whl\")"
    else:
        rule_name = "pep517_whl"
        rule_load = "load(\"@rules_py//uv/private/pep517_whl:pep517_whl.bzl\", \"pep517_whl\")"

    repository_ctx.file("BUILD.bazel", content = """
{rule_load}{frontend_load}{rust_layer_load}
load("@rules_py//py:defs.bzl", "py_binary")

py_binary(
    name = "build_tool",
    main = "@rules_py//uv/private/pep517_whl/tools:build_helper.py",
    srcs = ["@rules_py//uv/private/pep517_whl/tools:build_helper.py"],
    deps = {deps},
    include_console_scripts = True,
)
{frontend_target}{rust_layer_target}{vendored_crates_target}
{rule_name}(
    name = "whl",
    src = "{src}",
    tool = "{tool}",
    version = "{version}",{console_scripts_attr}{config_settings_attr}{monitor_memory_attr}{resource_set_attr}{patch_attrs}{toolchain_attrs}{cc_deps_attr}{vendored_crates_attr}
    visibility = ["//visibility:public"],
)

exports_files(
    ["BUILD.bazel"],
    visibility = ["//visibility:public"],
)
""".format(
        src = repository_ctx.attr.src,
        deps = repr(all_deps),
        console_scripts_attr = console_scripts_attr,
        config_settings_attr = config_settings_attr,
        monitor_memory_attr = monitor_memory_attr,
        rule_name = rule_name,
        rule_load = rule_load,
        frontend_load = frontend_load,
        rust_layer_load = rust_layer_load,
        rust_layer_target = rust_layer_target,
        vendored_crates_target = vendored_crates_target,
        vendored_crates_attr = vendored_crates_attr,
        frontend_target = frontend_target,
        tool = tool,
        version = repository_ctx.attr.version,
        resource_set_attr = resource_set_attr,
        patch_attrs = patch_attrs,
        toolchain_attrs = toolchain_attrs,
        cc_deps_attr = cc_deps_attr,
    ))

    # Reproducible only when no configure tool ran or the tool explicitly
    # declared `"reproducible": true` in its JSON output.
    return repository_ctx.repo_metadata(
        reproducible = _is_reproducible(repository_ctx.attr.configure_command, inspection),
    )

sdist_build = repository_rule(
    implementation = _sdist_build_impl,
    attrs = {
        "src": attr.label(),
        "deps": attr.label_list(),
        "available_deps_file": attr.label(
            mandatory = True,
            allow_single_file = [".json"],
            doc = "JSON file mapping normalized package names to build-dependency targets.",
        ),
        "build_deps_file": attr.label(
            allow_single_file = [".json"],
            doc = "Optional shared build graph used to exclude transitive self dependencies after this sdist is requested.",
        ),
        "package_install": attr.string(
            doc = "Exact install label of the package being built; required with build_deps_file.",
        ),
        "is_native": attr.string(default = "auto", values = ["auto", "true", "false"]),
        "configure_command": attr.string_list(
            default = [],
            doc = "Command to run as the sdist configure tool. Each element is " +
                  "either a literal string or a $(location <label>) reference. " +
                  "The archive path and context file are appended as the final " +
                  "two arguments. See //uv/private/sdist_configure:defs.bzl.",
        ),
        "version": attr.string(),
        "monitor_memory": attr.bool(
            default = False,
            doc = "Whether to report approximate Linux process-tree RSS for the wheel build.",
        ),
        "resource_set": attr.string(
            default = "default",
            doc = "bazel-lib resource_set name forwarded to the generated pep517_*whl(...) " +
                  "`resource_set` attribute, reserving local RAM/CPU for the wheel build " +
                  "action. Set via `uv.override_package(resource_set = ...)`.",
        ),
        "pre_build_patches": attr.label_list(default = []),
        "pre_build_patch_strip": attr.int(default = 1),
        "cargo_lock": attr.label(
            allow_single_file = True,
            doc = "Cargo.lock to vendor from and inject into the build in place of the sdist's. Set via `uv.override_package(cargo_lock = ...)`.",
        ),
        "rust_toolchain": attr.label(
            doc = "Project-level Rust toolchain; wired into the build when the sdist's build backend is Rust-based.",
        ),
        "rust_toolchain_type": attr.label(
            doc = "The rules_rust `//rust:toolchain_type` label resolved in the wheel action's execution group.",
        ),
        "extra_toolchains": attr.string_list(
            default = [],
            doc = "Toolchain labels forwarded to the generated pep517_native_whl(...) `build_toolchains` list. Set via `uv.override_package(toolchains = [...])`.",
        ),
        "extra_env": attr.string_dict(
            default = {},
            doc = "Environment variables forwarded to the generated pep517_native_whl(...) `env` dict. Values may reference $(VAR) make-variables from extra toolchains. Prefix an execroot-relative path with `$(EXECROOT)/` so it remains valid after the backend changes into the unpacked source tree. Set via `uv.override_package(env = {...})`.",
        ),
        "extra_cc_deps": attr.string_list(
            default = [],
            doc = "CcInfo target labels forwarded to the generated pep517_native_whl(...) `cc_deps` list, wiring their transitive headers and static archives into the native sdist build. Set via `uv.override_package(cc_deps = [...])`.",
        ),
        "config_settings": attr.string_list_dict(
            default = {},
            doc = "PEP 517 config settings forwarded to the generated pep517_*whl(...) `config_settings` attribute. Set via `uv.override_package(config_settings = {...})`.",
        ),
    },
)

sdist_build_test_util = struct(
    cargo_lock_attr = _cargo_lock_attr,
    cargo_lock_wiring = _cargo_lock_wiring,
    check_configure_result = _check_configure_result,
    crate_url = _crate_url,
    unsupported_crate_sources = _unsupported_crate_sources,
    config_settings_attr = _config_settings_attr,
    env_attr = _env_attr,
    is_reproducible = _is_reproducible,
    is_rust_build = _is_rust_build,
    lock_output = _lock_output,
    missing_rust_toolchain = _missing_rust_toolchain,
    missing_rust_toolchain_type = _missing_rust_toolchain_type,
    normalize_requirement = _normalize_requirement,
    pre_build_patch_cargo_layout_error = _pre_build_patch_cargo_layout_error,
    rust_wiring = _rust_wiring,
    sdist_build_impl = _sdist_build_impl,
)
