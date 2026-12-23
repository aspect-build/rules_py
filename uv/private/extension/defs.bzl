"""A Bazel module extension for resolving Python dependencies from a `uv.lock` file.

This extension provides a mechanism for resolving Python dependencies declared in a
`pyproject.toml` and locked in a `uv.lock` file. It generates a dependency graph,
handles platform-specific constraints, and creates repository rules for fetching
pre-built wheels (bdists) or building wheels from source (sdists).

The extension is designed to handle complex dependency scenarios, including:
- Cross-platform builds for different operating systems and architectures.
- Hermetic builds of source distributions.
- Dependency cycles, which are resolved by computing the strongly connected
  components (SCCs) of the dependency graph.

## Example

The following example shows how to use the `uv` module extension in a `MODULE.bazel`
file:

```starlark
uv = use_extension("@rules_py//uv:extensions.bzl", "uv")
uv.declare_hub(hub_name = "uv")
uv.project(
    hub_name = "uv",
    name = "my_project",
    pyproject = "//:pyproject.toml",
    lock = "//:uv.lock",
)
use_repo(uv, "uv")
```

This configuration declares a `uv` hub and registers a project with its
`pyproject.toml` and `uv.lock` files. The `use_repo` directive then makes the
resolved dependencies available in the `@uv` repository.

## Common Types

- **Dependency:** A tuple of `(project_id, package_name, version, extra)` that
  uniquely identifies a package within a lockfile. `project_id` is a unique
  identifier for the lockfile, `package_name` is the normalized name of the
  package, `version` is the package version, and `extra` is the optional extra
  (or `__base__` for the base package).
- **Marker:** A string representing a PEP 508 marker, used to specify
  environment-specific dependencies (e.g.,
  `"sys_platform == 'linux'"`).
- **SCC:** A Strongly Connected Component, which is a set of packages that have
  cyclic dependencies on each other.

## Appendix

[1] https://peps.python.org/pep-0751/
[2] https://peps.python.org/pep-0751/#locking-build-requirements-for-sdists
"""

load("@bazel_lib//lib:resource_sets.bzl", "resource_set_values")
load("@bazel_tools//tools/build_defs/repo:http.bzl", "http_file")
load("//py/private/interpreter:resolve.bzl", "resolve_host_interpreter_label")
load("//uv/private:normalize_name.bzl", "normalize_name")
load("//uv/private:normalize_version.bzl", "normalize_version")
load("//uv/private/constraints:repository.bzl", "configurations_hub")
load("//uv/private/git_archive:repository.bzl", "git_archive")
load("//uv/private/sdist_build:attrs.bzl", "validate_build_attrs")
load("//uv/private/sdist_build:repository.bzl", "sdist_build")
load("//uv/private/sdist_configure:defs.bzl", "DEFAULT_CONFIGURE_SCRIPT")
load("//uv/private/tomltool:toml.bzl", "toml")
load("//uv/private/uv_hub:repository.bzl", "DEP_GROUPS_REPO", "uv_dep_groups", "uv_hub")
load("//uv/private/uv_project:repository.bzl", "uv_project")
load("//uv/private/whl_install:dist_repository.bzl", "whl_dist")
load("//uv/private/whl_install:metadata.bzl", "parse_console_script")
load("//uv/private/whl_install:repository.bzl", "whl_install")
load(":graph_utils.bzl", "activate_extras", "collect_build_deps", "collect_sccs")
load(":lockfile.bzl", "build_marker_graph", "collect_bdists", "collect_configurations", "collect_sdists", "normalize_deps", "url_basename")
load(":marker_simplify.bzl", "conflict_group_extras")
load(":projectfile.bzl", "collate_versions_by_name", "collect_activated_extras", "extract_requirement_marker_pairs")

# attr.string_dict cannot distinguish omission from an explicitly empty map.
# The empty script name is invalid, so this sentinel cannot collide with a
# valid console-script declaration.
_CONSOLE_SCRIPTS_UNSET = {"": ""}

def _dist_sha256(dist):
    """The distribution's sha256 for http_file, or None for other hash algorithms."""
    hash = dist.get("hash", "")
    return hash[len("sha256:"):] if hash.startswith("sha256:") else None

def shared_install_key(install_cfg):
    """Order-sensitive identity for a wheel install shareable across lock universes.

    Two lockfiles that pin the same package version resolve to the same
    content-addressed `whl_dist` labels, so their `whl_install` selector repos
    generate byte-identical BUILD files and can collapse to one. Returns None
    for project-local installs (source builds, patches, extra deps/data), whose
    inputs are keyed per-lockfile and never interchangeable.
    """
    if install_cfg.sbuild or install_cfg.post_install_patches or install_cfg.extra_deps or install_cfg.extra_data:
        return None
    return json.encode([
        # Wheel selection keeps the first candidate on a specificity tie, so
        # ordering is significant and the pairs stay as an ordered list.
        install_cfg.whls.items(),
        install_cfg.exclude_glob,
        install_cfg.testonly,
    ])

def dedupe_shared_installs(install_cfgs):
    """Drop duplicate shareable installs, returning `{dropped_id: canonical_id}`.

    Mutates `install_cfgs` in place, keeping the first install of each identity
    as the canonical repo. Callers rewrite references to dropped ids through the
    returned remap so no dangling `@dropped//:install` label survives.
    """
    seen = {}
    id_remap = {}
    for install_id in install_cfgs:
        key = shared_install_key(install_cfgs[install_id])
        if key == None:
            continue
        canonical = seen.get(key)
        if canonical == None:
            seen[key] = install_id
        else:
            id_remap[install_id] = canonical
    for dropped in id_remap:
        install_cfgs.pop(dropped)
    return id_remap

def shared_bdist_exclusions(install_cfgs):
    """Group each consumed wheel's exclude_glob across its consumers.

    Derive filtered layouts once when every consumer agrees on its exclusions.
    Shared wheels with conflicting exclusions retain their RECORD paths so each
    install can derive its own layout. Exclusions are compared as sets, since
    glob order and duplicates do not change which files are removed.

    Returns:
      A struct with `exclusions`, `{bdist_name: sorted exclude_glob}` for
      wheels whose consumers agree, and `conflicting`, the set (as
      `{bdist_name: True}`) of wheels whose consumers disagree.
    """
    exclusions = {}
    conflicting = {}
    for install_cfg in install_cfgs.values():
        globs = sorted({pattern: None for pattern in install_cfg.exclude_glob}.keys())
        for whl_label in install_cfg.whls.values():
            if not whl_label:
                continue
            bdist_name = whl_label.split("//", 1)[0].lstrip("@")
            if bdist_name in conflicting:
                continue
            if exclusions.setdefault(bdist_name, globs) != globs:
                exclusions.pop(bdist_name)
                conflicting[bdist_name] = True
    return struct(exclusions = exclusions, conflicting = conflicting)

def map_scc_installs(scc_graph, install_table):
    """Map SCC members to install labels, merging markers for shared targets.

    Args:
        scc_graph: SCC IDs mapped to member dependencies and marker sets.
        install_table: Dependency tuples mapped to their install labels.

    Returns:
        SCC IDs mapped to install labels and their combined marker sets.
        Members without installs, such as extra pseudo-packages, are omitted.
    """
    mapped = {}
    for scc_id, members in scc_graph.items():
        installs = {}
        for member, markers in members.items():
            if member in install_table:
                installs.setdefault(install_table[member], {}).update(markers)
        mapped[scc_id] = installs
    return mapped

def parse_declared_console_script(name, entry_point):
    """Canonicalize one override_package console-script declaration.

    Args:
        name: Script name installed under the venv's bin directory.
        entry_point: Python entry point encoded as module:object.

    Returns:
        The canonical name=module:object string, or None when invalid.
    """
    whitespace = [" ", "\t", "\n", "\r"]
    if (
        name in ("", ".", "..") or
        "/" in name or
        "\\" in name or
        "=" in name or
        "=" in entry_point or
        "[" in entry_point or
        "]" in entry_point or
        len(entry_point.split(":")) != 2 or
        any([char in name or char in entry_point for char in whitespace])
    ):
        return None
    parsed = parse_console_script("{}={}".format(name, entry_point))
    return parsed[1] if parsed != None else None

def _merge_scc_dep_markers_by_surface_package(marked_deps):
    """Merge SCC dep markers, re-keyed from lock tuple to surface package name.

    SCC external deps are keyed by the fully versioned lock tuple, but the
    generated hub targets key on the surface package alias. Merging across all
    versions lets split dependencies (e.g. chdb -> pyarrow) preserve their full
    platform coverage instead of overwriting each other.
    """
    merged = {}
    for dep, markers in marked_deps.items():
        merged.setdefault(dep[1], {}).update(markers)
    return merged

def _parse_hubs(module_ctx):
    """Collect the set of hub names declared across all modules.

    The result is used only to validate that each `uv.project()` refers to a
    declared hub. Uniqueness across repositories is deliberately NOT enforced:
    the conventional `@pypi` hub may be referenced by many modules, since build
    configuration is disambiguated on the venv, not the hub.

    Args:
        module_ctx: The Bazel module context.

    Returns:
        The set of declared hub names.
    """
    hub_specs = set()

    for mod in module_ctx.modules:
        for hub in mod.tags.declare_hub:
            if hub.hub_name == DEP_GROUPS_REPO:
                fail("uv.declare_hub(hub_name = \"{}\"): that name is reserved for the repo that lists every hub's dep_groups. Pick another hub name.".format(hub.hub_name))
            hub_specs.add(hub.hub_name)

    return hub_specs

def _resolve_rust_toolchain_type(toolchain, toolchain_type, module_name):
    """Resolve the rules_rust toolchain_type for one `uv.rust_toolchain()` tag."""
    if toolchain_type != None:
        return struct(label = toolchain_type, error = None)
    if toolchain.repo_name and toolchain.package == "rust/toolchain":
        return struct(label = Label("@@%s//rust:toolchain_type" % toolchain.repo_name), error = None)
    return struct(
        label = None,
        error = (
            "uv.rust_toolchain() in module '{}': cannot infer `toolchain_type` from '{}'; " +
            "pass `toolchain_type` explicitly (e.g. `toolchain_type = \"@rules_rust//rust:toolchain_type\"`)."
        ).format(module_name, toolchain),
    )

def parse_rust_toolchains(tags, project_locks, module_name):
    """Index a module's `uv.rust_toolchain()` tags by scope.

    Args:
        tags: The module's `rust_toolchain` tags (anything with `lock`,
            `toolchain`, and optional `toolchain_type` fields).
        project_locks: Lock labels of the module's own `uv.project()` tags.
        module_name: For error messages.

    Returns:
        struct(default, by_lock, error): `default` is the module-wide entry or
        None; `by_lock` maps a lock label to its entry; `error` is the message
        to fail with, or None. Each entry is `struct(toolchain, toolchain_type)`.
        Two tags with the same scope, an unknown lock, or a target whose
        toolchain_type cannot be inferred without an explicit `toolchain_type`
        are errors.
    """
    default = None
    by_lock = {}
    for tag in tags:
        resolved_type = _resolve_rust_toolchain_type(tag.toolchain, getattr(tag, "toolchain_type", None), module_name)
        if resolved_type.error:
            return struct(default = None, by_lock = {}, error = resolved_type.error)
        entry = struct(toolchain = tag.toolchain, toolchain_type = resolved_type.label)
        if tag.lock != None and tag.lock not in project_locks:
            err = "uv.rust_toolchain() refers to lock '{}', but module '{}' has no uv.project() for that lock.".format(tag.lock, module_name)
        elif tag.lock != None:
            err = "uv.rust_toolchain() in module '{}': lock '{}' is declared twice.".format(module_name, tag.lock) if tag.lock in by_lock else None
            by_lock[tag.lock] = entry
        else:
            err = "uv.rust_toolchain() in module '{}': more than one module-wide declaration; scope all but one with `lock`.".format(module_name) if default != None else None
            default = entry
        if err:
            return struct(default = None, by_lock = {}, error = err)
    return struct(default = default, by_lock = by_lock, error = None)

def resolve_rust_toolchain(rust_toolchains, lock):
    """The Rust toolchain entry for one project's sdists: its lock's declaration, else the module's, else None.

    Args:
        rust_toolchains: As returned by parse_rust_toolchains.
        lock: The project's lock label.

    Returns:
        `struct(toolchain, toolchain_type)`, or None.
    """
    return rust_toolchains.by_lock.get(lock) or rust_toolchains.default

def select_sdist(package, sdist, no_build_packages, no_binary_packages, lock):
    """Applies `[tool.uv] no-build-package` to a lock package's sdist.

    Args:
        package: the `[[package]]` record from the lockfile.
        sdist: the sdist repo for the package, or None if the lock has none.
        no_build_packages: dict keyed by normalized name from `no-build-package`.
        no_binary_packages: dict keyed by normalized name from `no-binary-package`.
        lock: the lockfile label, for error messages.

    Returns:
        A `(sdist, error)` pair. `sdist` is None when the package must never
        be built from source. `error` is a message to fail with, or None.
    """
    name = normalize_name(package["name"])
    if name not in no_build_packages:
        return sdist, None
    if name in no_binary_packages:
        return None, "Package {} in lockfile {} is in both [tool.uv] no-build-package and no-binary-package, so it can be neither built nor installed from a wheel".format(package["name"], lock)
    if not package.get("wheels"):
        return None, "Package {} is in [tool.uv] no-build-package but lockfile {} has no wheel for it".format(package["name"], lock)
    return None, None

def _parse_projects(module_ctx, hub_specs):
    """Resolve every `uv.project()` declaration into repository-rule inputs.

    For each project the `pyproject.toml` and `uv.lock` are decoded, the
    dependency graph and its strongly connected components are computed, and the
    per-package install/build/override configuration is assembled.

    Args:
        module_ctx: The Bazel module context.
        hub_specs: Hub names known to be declared, as returned by `_parse_hubs`;
            used to reject projects that reference an undeclared hub.

    Returns:
        A struct of the inputs consumed by `_uv_impl`, with fields:

          - project_cfgs: `{project_id -> {dep_to_scc, scc_deps, scc_graph}}`
            graph data, JSON-encoded downstream.
          - hub_cfgs: `{hub_name -> {configurations, packages}}` aggregated
            per-hub configuration/package surface.
          - install_cfgs: `{whl_install key -> install struct}` wiring each
            resolved package to its wheels, optional sbuild and patches.
          - sbuild_cfgs: `{sbuild_id -> sdist_build struct}` for packages that
            may build a wheel from source.
          - whl_cfgs: platform configuration matrix for `configurations_hub`.
          - sdist_cfgs / bdist_cfgs: `{name -> fetch spec}` for `http_file` /
            `git_archive` downloads.
    """

    hub_cfgs = {}
    project_cfgs = {}
    whl_configurations = {}

    sdist_specs = {}
    sdist_table = {}

    bdist_specs = {}
    bdist_table = {}

    sbuild_specs = {}

    install_cfgs = {}
    install_table = {}

    # FIXME: Collect build deps files/annotations
    for mod in module_ctx.modules:
        project_locks = set([project.lock for project in mod.tags.project])
        for override in mod.tags.override_package:
            if override.lock == None and override.target != None:
                fail("uv.override_package() for '{}': `target` requires `lock`.".format(override.name))
            if override.lock != None and override.lock not in project_locks:
                fail("uv.override_package() for '{}' refers to lock '{}', but module '{}' has no uv.project() for that lock.".format(
                    override.name,
                    override.lock,
                    mod.name,
                ))

            if override.pre_build_patch_strip != 1 and not override.pre_build_patches:
                fail("uv.override_package() for '{}': `pre_build_patch_strip` requires `pre_build_patches`.".format(override.name))
            if override.post_install_patch_strip != 1 and not override.post_install_patches:
                fail("uv.override_package() for '{}': `post_install_patch_strip` requires `post_install_patches`.".format(override.name))

            has_target = override.target != None
            has_modifications = (
                override.testonly or
                override.console_scripts != _CONSOLE_SCRIPTS_UNSET or
                override.pre_build_patches or
                override.post_install_patches or
                override.exclude_glob or
                override.extra_deps or
                override.extra_data or
                override.toolchains or
                override.env or
                override.config_settings or
                override.cargo_lock or
                override.cc_deps or
                override.monitor_memory or
                override.resource_set != "default"
            )
            if has_target and has_modifications:
                fail("uv.override_package() for '{}': `target` is mutually exclusive with modification attributes. Use `target` for full replacement OR build, patch, and data attributes for modifications, not both.".format(override.name))
            if not has_target and not has_modifications:
                fail("uv.override_package() for '{}': must specify either `target` for full replacement or at least one modification attribute (testonly, console_scripts, pre_build_patches, post_install_patches, exclude_glob, extra_deps, extra_data, toolchains, env, config_settings, cargo_lock, cc_deps, monitor_memory, resource_set).".format(override.name))

        unscoped_matches = {i: 0 for i, override in enumerate(mod.tags.override_package) if override.lock == None}

        rust_toolchains = parse_rust_toolchains(mod.tags.rust_toolchain, project_locks, mod.name)
        if rust_toolchains.error:
            fail(rust_toolchains.error)

        for project in mod.tags.project:
            project_data = toml.decode_file(module_ctx, project.pyproject)
            lock_data = toml.decode_file(module_ctx, project.lock)

            # The stamp derives from the project name: stable across reloads and
            # unique within a hub. Repository keys are rebuilt whenever the toml
            # changes, so a human-readable stamp is safe to reuse.
            project_stamp = normalize_name(project_data["project"]["name"])
            project_id = "project__" + project_stamp

            project_name = project.name or project_data["project"]["name"]

            if project.hub_name not in hub_specs:
                fail("Project {} in {} refers to hub {} which is not configured for that module. Please declare it.".format(project_name, mod.name, project.hub_name))

            no_build_packages = {
                normalize_name(p): True
                for p in project_data.get("tool", {}).get("uv", {}).get("no-build-package", [])
            }

            no_binary_packages = {
                normalize_name(p): True
                for p in project_data.get("tool", {}).get("uv", {}).get("no-binary-package", [])
            }

            default_versions, package_versions, lock_data = normalize_deps(project_id, lock_data)

            def _resolve(package):
                name = normalize_name(package["name"])
                if "version" in package:
                    return (project_id, name, package["version"], "__base__")
                elif name in default_versions:
                    return default_versions[name]
                return None

            lock_build_dep_anns = {}
            lock_native_anns = {}
            for ann in mod.tags.annotate_packages:
                if ann.lock == project.lock:
                    annotations = toml.decode_file(module_ctx, ann.src)
                    for package in annotations.get("package", []):
                        k = _resolve(package)
                        if k == None:
                            # Allow a shared annotation file to include entries for other locks.
                            continue
                        if "native" in package:
                            if type(package["native"]) != "bool":
                                fail("Annotation `native` for package {} in {} must be a boolean, got {}".format(package["name"], ann.src, repr(package["native"])))
                            lock_native_anns[k] = package["native"]
                        if "build-dependencies" in package:
                            deps = []
                            skip = False
                            for dep in package["build-dependencies"]:
                                resolved = _resolve(dep)
                                if resolved == None:
                                    skip = True
                                    break
                                deps.append(resolved)
                            if not skip:
                                lock_build_dep_anns[k] = deps

            package_overrides = {}
            package_console_scripts = {}
            testonly_packages = {}
            for i, override in enumerate(mod.tags.override_package):
                if override.lock != None and override.lock != project.lock:
                    continue

                name = normalize_name(override.name)
                available_versions = package_versions.get(name, {})
                if override.lock == None and not available_versions:
                    continue

                v = override.version or default_versions.get(name, (None, None, None, None))[2]
                if not v:
                    fail("Overridden project {} neither specifies a version nor has an implied singular version in lock {}!".format(override.name, project.lock))
                if v not in available_versions:
                    if override.lock == None:
                        continue
                    fail("uv.override_package() for package '{}' selects version '{}', which is absent from lock '{}'; available versions: {}".format(
                        override.name,
                        v,
                        project.lock,
                        sorted(available_versions.keys()),
                    ))

                override_key = (name, v)
                if override_key in package_overrides:
                    fail("Duplicate uv.override_package() for package '{}' version '{}' in lock '{}'. Each (lock, name, version) triple may only be overridden once.".format(
                        override.name,
                        v,
                        project.lock,
                    ))

                if override.lock == None:
                    unscoped_matches[i] += 1

                console_scripts = None
                if override.console_scripts != _CONSOLE_SCRIPTS_UNSET:
                    console_scripts = []
                    for raw_script_name, raw_entry_point in sorted(override.console_scripts.items()):
                        console_script = parse_declared_console_script(raw_script_name, raw_entry_point)
                        if console_script == None:
                            fail("uv.override_package() for '{}=={}' in lock '{}': `console_scripts` must map valid script names to `module:object` entry points; got {} = {}".format(
                                override.name,
                                v,
                                project.lock,
                                repr(raw_script_name),
                                repr(raw_entry_point),
                            ))
                        console_scripts.append(console_script)

                has_target = override.target != None
                package_overrides[override_key] = override
                package_console_scripts[override_key] = console_scripts
                if override.testonly:
                    testonly_packages[name] = True

                k = (project_id, normalize_name(override.name), v, "__base__")
                if has_target:
                    if module_ctx.getenv("RULES_PY_UV_VERBOSE", ""):
                        print("Overriding {}@{} in {} with {}".format(override.name, v, project_name, override.target))
                    install_table[k] = str(override.target)

            lock_build_deps = None

            marker_graph = build_marker_graph(project_id, lock_data)

            bd, bt = collect_bdists(lock_data)
            bdist_specs.update(bd)
            bdist_table.update(bt)

            sd, st = collect_sdists(project_stamp, lock_data)
            sdist_specs.update(sd)
            sdist_table.update(st)

            whl_configurations.update(collect_configurations(lock_data))

            configuration_names, activated_extras = collect_activated_extras(
                project.lock,
                project_id,
                project_data,
                lock_data,
                default_versions,
                marker_graph,
                package_versions,
                include_project_dependencies = project.include_project_dependencies,
            )
            version_activations = collate_versions_by_name(activated_extras)

            # SCC graph shapes:
            #   scc_graph:        {scc_id -> {member -> markers}}
            #   scc_deps:         {scc_id -> {dep -> markers}}
            #   package_cfg_sccs: {package -> {cfg -> scc_id}}
            scc_graph = {}
            scc_deps = {}
            package_cfg_sccs = {}

            # Shared across configurations so SCCs with identical content share
            # one id; content differing only in deps/markers stays distinct.
            scc_id_state = {}
            conflict_extras = conflict_group_extras(
                project_data,
                lock_data,
                configuration_names,
                include_project_dependencies = project.include_project_dependencies,
            )
            for cfg in configuration_names:
                cfgd_marker_graph = activate_extras(marker_graph, activated_extras, cfg, conflict_extras.get(cfg))
                cfgd_dep_to_scc, cfgd_scc_graph, cfgd_scc_deps = collect_sccs(cfgd_marker_graph, scc_id_state)

                # Aggregated across configurations; markers that vary per graph
                # are intentionally flattened here.
                scc_graph.update(cfgd_scc_graph)
                scc_deps.update(cfgd_scc_deps)

                for package, scc in cfgd_dep_to_scc.items():
                    package_cfg_sccs.setdefault(package, {})[cfg] = scc

            marked_package_cfg_sccs = {}
            for package, cfgs in version_activations.items():
                for cfg, versions in cfgs.items():
                    for version, markers in versions.items():
                        marked_package_cfg_sccs.setdefault(package, {}).setdefault(cfg, {}).setdefault(package_cfg_sccs[version][cfg], {}).update(markers)

            # The lock may contain inactive dev-only packages. Keep the SCCs
            # reachable from emitted aliases so they cannot leak into Gazelle.
            reachable_sccs = {
                scc_id: True
                for cfgs in marked_package_cfg_sccs.values()
                for sccs in cfgs.values()
                for scc_id in sccs
            }
            missing_sccs = [scc_id for scc_id in reachable_sccs if scc_id not in scc_graph]
            if missing_sccs:
                fail("Surface package aliases reference missing SCCs: {}".format(missing_sccs))

            scc_graph = {scc_id: members for scc_id, members in scc_graph.items() if scc_id in reachable_sccs}
            scc_deps = {scc_id: deps for scc_id, deps in scc_deps.items() if scc_id in reachable_sccs}
            for scc_id, deps in scc_deps.items():
                for dep in deps:
                    if dep[1] not in marked_package_cfg_sccs:
                        fail("SCC {} depends on package {} without a surface alias".format(scc_id, dep[1]))

            if testonly_packages:
                for _ in range(len(scc_graph)):
                    changed = False
                    for scc_id, members in scc_graph.items():
                        member_names = [member[1] for member in members]
                        if not (
                            any([name in testonly_packages for name in member_names]) or
                            any([dep[1] in testonly_packages for dep in scc_deps.get(scc_id, {})])
                        ):
                            continue
                        for name in member_names:
                            if name not in testonly_packages:
                                testonly_packages[name] = True
                                changed = True
                    if not changed:
                        break

            # Pre-build the per-project available_deps mapping from the
            # lockfile. This gives each sdist configure tool visibility
            # into the packages within this project's dependency perimeter.
            project_available_deps = {}
            build_package_keys = {}
            project_has_sbuilds = False
            for package in lock_data.get("package", []):
                if "editable" in package.get("source", {}) or "virtual" in package.get("source", {}):
                    continue
                pkg_name = normalize_name(package["name"])
                package_key = (project_id, package["name"], package["version"], "__base__")
                build_package_keys.setdefault(pkg_name, {}).setdefault(package_key, {}).update({
                    marker: 1
                    for marker in package.get("resolution-markers") or [""]
                })
                project_available_deps[pkg_name] = "@{}//private/build_deps:{}".format(project_id, pkg_name)

            for package in lock_data.get("package", []):
                install_key = (project_id, package["name"], package["version"], "__base__")
                k = "whl_install__{}__{}__{}".format(project_stamp, package["name"], normalize_version(package["version"]))
                install_target = "@{}//:install".format(k)
                existing_target = install_table.get(install_key)
                if existing_target != None and existing_target != install_target:
                    # Already populated by a uv.override_package(target=...); skip.
                    continue
                elif "virtual" in package["source"]:
                    override_key = (normalize_name(package["name"]), package["version"])
                    if override_key in package_overrides:
                        fail("Virtual package {} in lockfile {} cannot use a modification-only `uv.override_package()` annotation because it is not installed.".format(package["name"], project.lock))
                    continue
                elif "editable" in package["source"]:
                    if normalize_name(package["name"]) == normalize_name(project_name):
                        override_key = (normalize_name(package["name"]), package["version"])
                        if override_key in package_overrides:
                            fail("Editable project package {} in lockfile {} cannot use a modification-only `uv.override_package()` annotation because the workspace supplies it.".format(package["name"], project.lock))
                        continue
                    else:
                        fail("Editable package {} in lockfile {} doesn't have a mandatory `uv.override_package(target = ...)` annotation!".format(package["name"], project.lock))

                install_table[install_key] = install_target
                sbuild_id = "sdist_build__{}__{}__{}".format(project_stamp, package["name"], normalize_version(package["version"]))
                sdist, no_build_error = select_sdist(package, sdist_table.get(sbuild_id), no_build_packages, no_binary_packages, project.lock)
                if no_build_error:
                    fail(no_build_error)
                override_key = (normalize_name(package["name"]), package["version"])
                pkg_override = package_overrides.get(override_key)
                sbuild_console_scripts = package_console_scripts.get(override_key)

                # WARNING: Loop invariant; this flag needs to be False by
                # default and set if we do a build.
                has_sbuild = False

                is_no_binary = normalize_name(package["name"]) in no_binary_packages

                if is_no_binary and not sdist:
                    fail("Package {} is in [tool.uv] no-binary-package but has no sdist in the lockfile".format(package["name"]))
                if pkg_override and not sdist:
                    validate_build_attrs(
                        console_scripts = sbuild_console_scripts,
                        resource_set = pkg_override.resource_set,
                        env = pkg_override.env,
                        config_settings = pkg_override.config_settings,
                        error = "uv.override_package() for '{}=={}' in lock '{}': build-only attributes require a source distribution, but {}: {{}}".format(
                            package["name"],
                            package["version"],
                            project.lock,
                            "the package is in [tool.uv] no-build-package" if normalize_name(package["name"]) in no_build_packages else "the lock record has only wheels",
                        ),
                        monitor_memory = pkg_override.monitor_memory,
                        pre_build_patches = pkg_override.pre_build_patches,
                        pre_build_patch_strip = pkg_override.pre_build_patch_strip,
                        cargo_lock = pkg_override.cargo_lock,
                        supported = [],
                        toolchains = pkg_override.toolchains,
                        cc_deps = pkg_override.cc_deps,
                    )
                if sdist:
                    project_has_sbuilds = True
                    # HACK: Note that we resolve these LAZILY so that
                    # bdist-only or fully overridden configurations don't
                    # have to provide the build tools.

                    # FIXME: We can read the [build-system] requires=
                    # property if it exists for the sdist. Question is how
                    # to defer choosing deps until the repo rule when we
                    # could do pyproject.toml introspection.
                    ann_key = (project_id, normalize_name(package["name"]), package["version"], "__base__")
                    build_deps = lock_build_dep_anns.get(ann_key) or []
                    is_native = "auto"
                    if ann_key in lock_native_anns:
                        is_native = "true" if lock_native_anns[ann_key] else "false"
                    if lock_build_deps == None:
                        # For optional sdist fallbacks (sdist present but a
                        # wheel will be picked at install time), tolerate a
                        # lock that doesn't carry `default_build_dependencies`
                        # — the sbuild target is never selected, so demanding
                        # the build tools would force every project to pin
                        # them. Fail eagerly when sbuild is guaranteed to be
                        # selected: forced builds (`no-binary-package`) or
                        # sdist-only packages (no wheels in the lock). Other
                        # platform-mismatch cases can't be detected here
                        # because we don't know the target build platform.
                        sbuild_required = is_no_binary or not package.get("wheels", [])
                        lock_build_deps = [
                            it[0]
                            for req in project.default_build_dependencies
                            for it in extract_requirement_marker_pairs(project.lock, project_id, req, default_versions, package_versions, fail_if_missing = sbuild_required)
                        ]

                    build_deps = list(set(build_deps + lock_build_deps))

                    pre_build_patches = []
                    pre_build_patch_strip = 1
                    if pkg_override and pkg_override.pre_build_patches:
                        pre_build_patches = [str(p) for p in pkg_override.pre_build_patches]
                        pre_build_patch_strip = pkg_override.pre_build_patch_strip

                    # `toolchains` / `env` / `cc_deps` on `uv.override_package`
                    # augment the defaults baked into sdist_build's BUILD
                    # template; they don't replace them. Empty == no
                    # augmentation.
                    extra_toolchains = []
                    extra_env = {}
                    extra_cc_deps = []
                    config_settings = {}
                    cargo_lock = None
                    monitor_memory = False
                    resource_set = "default"
                    if pkg_override:
                        extra_toolchains = [str(t) for t in pkg_override.toolchains]
                        extra_env = pkg_override.env
                        extra_cc_deps = [str(d) for d in pkg_override.cc_deps]
                        config_settings = pkg_override.config_settings
                        cargo_lock = pkg_override.cargo_lock
                        monitor_memory = pkg_override.monitor_memory
                        resource_set = pkg_override.resource_set

                    project_rust_toolchain = resolve_rust_toolchain(rust_toolchains, project.lock)
                    sbuild_specs[sbuild_id] = struct(
                        src = sdist,
                        deps = ["@{0}//:{1}".format(*it) for it in build_deps],
                        is_native = is_native,
                        version = package["version"],
                        pre_build_patches = pre_build_patches,
                        pre_build_patch_strip = pre_build_patch_strip,
                        project_id = project_id,
                        package_install = install_target,
                        extra_toolchains = extra_toolchains,
                        extra_env = extra_env,
                        extra_cc_deps = extra_cc_deps,
                        config_settings = config_settings,
                        cargo_lock = cargo_lock,
                        monitor_memory = monitor_memory,
                        resource_set = resource_set,
                        rust_toolchain = project_rust_toolchain.toolchain if project_rust_toolchain != None else None,
                        rust_toolchain_type = project_rust_toolchain.toolchain_type if project_rust_toolchain != None else None,
                    )

                    has_sbuild = True

                post_install_patches = []
                post_install_patch_strip = 1
                exclude_glob = []
                extra_deps = []
                extra_data = []
                if pkg_override and not pkg_override.target:
                    post_install_patches = [str(p) for p in pkg_override.post_install_patches]
                    post_install_patch_strip = pkg_override.post_install_patch_strip
                    exclude_glob = pkg_override.exclude_glob
                    extra_deps = [str(d) for d in pkg_override.extra_deps]
                    extra_data = [str(d) for d in pkg_override.extra_data]

                # uv can emit multiple lock records for the same package/version
                # (e.g. resolution-marker forks), each carrying a different
                # subset of wheels. Merge with any previously translated record
                # for the same install instead of overwriting (and thus
                # dropping) it.
                whls = {}
                if not is_no_binary:
                    prev_cfg = install_cfgs.get(k)
                    if prev_cfg:
                        whls.update(prev_cfg.whls)
                    for whl in package.get("wheels", []):
                        basename = url_basename(whl["url"])
                        whls[basename] = bdist_table.get(whl["url"])

                install_cfgs[k] = struct(
                    whls = whls,
                    sbuild = "@{}//:whl".format(sbuild_id) if has_sbuild else None,
                    sbuild_console_scripts = sbuild_console_scripts,
                    post_install_patches = post_install_patches,
                    post_install_patch_strip = post_install_patch_strip,
                    exclude_glob = exclude_glob,
                    extra_deps = extra_deps,
                    extra_data = extra_data,
                    testonly = pkg_override.testonly if pkg_override else False,
                )

            # Build requirements need their runtime dependencies even when
            # neither is activated by the consuming project's dependency group.
            # Keep this graph separate from the runtime aliases and Gazelle index.
            project_build_deps = None
            if project_has_sbuilds:
                build_dep_to_scc, build_scc_graph, build_scc_deps = collect_build_deps(marker_graph)
                build_packages = {
                    pkg_name: [
                        {
                            "deps": [
                                install_table[package_key],
                                "//private/build_deps/sccs:" + build_dep_to_scc[package_key],
                            ],
                            "markers": versions[package_key],
                        }
                        for package_key in sorted(versions)
                    ]
                    for pkg_name, versions in build_package_keys.items()
                }

                marked_build_scc_graph = map_scc_installs(build_scc_graph, install_table)
                for scc_id, deps in build_scc_deps.items():
                    for dep, markers in deps.items():
                        marked_build_scc_graph[scc_id].setdefault("//private/build_deps/sccs:" + build_dep_to_scc[dep], {}).update(markers)

                project_build_deps = {
                    "packages": build_packages,
                    "scc_graph": marked_build_scc_graph,
                }

            # These structures are re-keyed into JSON-serializable shapes for the
            # repo-rule boundary. Structured keys are preserved verbatim and
            # re-parsed on the other side; mangling happens there as needed.
            #
            # FIXME: extract a re-keying helper.
            project_cfgs[project_id] = struct(
                available_deps = project_available_deps if project_has_sbuilds else None,
                build_deps = project_build_deps,
                dep_to_scc = marked_package_cfg_sccs,
                testonly_packages = testonly_packages,
                scc_deps = {
                    k: _merge_scc_dep_markers_by_surface_package(deps)
                    for k, deps in scc_deps.items()
                },
                scc_graph = {
                    scc_id: {
                        install_table[m]: markers
                        for m, markers in members.items()
                        # Extras etc. have no install table presence
                        if m in install_table
                    }
                    for scc_id, members in scc_graph.items()
                },
            )

            hub_cfg = hub_cfgs.setdefault(project.hub_name, struct(
                configurations = {},
                packages = {},
                testonly_packages = {},
            ))
            hub_cfg.testonly_packages.update(testonly_packages)

            for cfg in configuration_names:
                if cfg in hub_cfg.configurations:
                    fail("Conflict on configuration name {} in hub {}".format(cfg, project.hub_name))

            hub_cfg.configurations.update({
                name: project_id
                for name in configuration_names
            })

            # Build a {requirement: {cfg: target mapping}}
            for package, cfgs in version_activations.items():
                for cfg in cfgs:
                    hub_cfg.packages.setdefault(package, {})[cfg] = "@{}//:{}".format(project_id, package)

        for i, override in enumerate(mod.tags.override_package):
            if override.lock == None and not unscoped_matches[i]:
                if override.version:
                    fail("uv.override_package() for '{}=={}' matches no uv.project() locks in module '{}'.".format(override.name, override.version, mod.name))
                fail("uv.override_package() for '{}' matches no uv.project() locks in module '{}'.".format(override.name, mod.name))

    # Collapse installs that resolve identically across lock universes into one
    # repo, then rewrite install labels in the runtime and build-dependency
    # graphs so dropped ids leave no dangling references.
    id_remap = dedupe_shared_installs(install_cfgs)
    if id_remap:
        target_remap = {
            "@{}//:install".format(dropped): "@{}//:install".format(canonical)
            for dropped, canonical in id_remap.items()
        }
        project_cfgs = {
            project_id: struct(
                available_deps = pc.available_deps,
                build_deps = {
                    "packages": {
                        package: [
                            {
                                "deps": [target_remap.get(target, target) for target in candidate["deps"]],
                                "markers": candidate["markers"],
                            }
                            for candidate in candidates
                        ]
                        for package, candidates in pc.build_deps["packages"].items()
                    },
                    "scc_graph": {
                        scc_id: {
                            target_remap.get(target, target): markers
                            for target, markers in members.items()
                        }
                        for scc_id, members in pc.build_deps["scc_graph"].items()
                    },
                } if pc.build_deps != None else None,
                dep_to_scc = pc.dep_to_scc,
                scc_deps = pc.scc_deps,
                testonly_packages = pc.testonly_packages,
                scc_graph = {
                    scc_id: {
                        target_remap.get(target, target): markers
                        for target, markers in members.items()
                    }
                    for scc_id, members in pc.scc_graph.items()
                },
            )
            for project_id, pc in project_cfgs.items()
        }

    return struct(
        project_cfgs = project_cfgs,
        hub_cfgs = hub_cfgs,
        install_cfgs = install_cfgs,
        sbuild_cfgs = sbuild_specs,
        whl_cfgs = whl_configurations,
        sdist_cfgs = sdist_specs,
        bdist_cfgs = bdist_specs,
    )

def _uv_impl(module_ctx):
    """The implementation function for the `uv` module extension.

    This function is the main entry point for the module extension. It orchestrates
    the entire dependency resolution process, which includes:
    - Parsing `uv.declare_hub()` and `uv.project()` declarations.
    - Generating repository rules for fetching and building all the declared
      dependencies.
    - Generating a `uv_project` repository rule for each pyproject.toml, which
      contains the resolved dependency graph for that project according to the
      matching lockfile.
    - Generating a `uv_hub` repository rule for each hub, which contains the
      aggregated dependency information for all the projects in that hub.

    Args:
        module_ctx: The Bazel module context.
    """

    hub_specs = _parse_hubs(module_ctx)

    cfg = _parse_projects(module_ctx, hub_specs)

    configurations_hub(
        name = "rules_py_pip_configurations",
        configurations = cfg.whl_cfgs,
    )

    for sdist_name, sdist_cfg in cfg.sdist_cfgs.items():
        if "file" in sdist_cfg:
            sdist_cfg = sdist_cfg["file"]
            http_file(
                name = sdist_name,
                url = sdist_cfg["url"],
                sha256 = _dist_sha256(sdist_cfg),
                downloaded_file_path = url_basename(sdist_cfg["url"]),
            )

        elif "git" in sdist_cfg:
            git_cfg = sdist_cfg["git"]
            git_archive(
                name = sdist_name,
                remote = git_cfg["remote"],
                commit = git_cfg.get("commit"),
                ref = git_cfg.get("ref"),
            )

        else:
            fail("Unsupported archive! {}".format(repr(sdist_cfg)))

    bdist_exclusions = shared_bdist_exclusions(cfg.install_cfgs)

    for bdist_name, bdist_cfg in cfg.bdist_cfgs.items():
        # A per-wheel repo that downloads the wheel AND peeks its RECORD for the
        # install layout, so only the wheel a config selects is ever fetched.
        whl_dist(
            name = bdist_name,
            url = bdist_cfg["url"],
            sha256 = _dist_sha256(bdist_cfg) or "",
            downloaded_file_path = url_basename(bdist_cfg["url"]),
            exclude_glob = bdist_exclusions.exclusions.get(bdist_name, []),
            carry_record_paths = bdist_name in bdist_exclusions.conflicting,
        )

    # Resolve the sdist configure tool. The default is our bundled
    # detect_native.py, run with a PBS interpreter for the host platform.
    default_configure_interpreter = resolve_host_interpreter_label(module_ctx)
    default_configure_command = []
    if default_configure_interpreter:
        default_configure_command = [
            "$(location {})".format(default_configure_interpreter),
            "$(location {})".format(DEFAULT_CONFIGURE_SCRIPT),
        ]

    for sbuild_id, sbuild_cfg in cfg.sbuild_cfgs.items():
        sbuild_kwargs = {
            "name": sbuild_id,
            "available_deps_file": "@{}//:available_deps.json".format(sbuild_cfg.project_id),
            "build_deps_file": "@{}//:build_deps.json".format(sbuild_cfg.project_id),
            "package_install": sbuild_cfg.package_install,
            "src": sbuild_cfg.src,
            "deps": sbuild_cfg.deps,
            "is_native": sbuild_cfg.is_native,
            "version": sbuild_cfg.version,
        }

        if default_configure_command:
            sbuild_kwargs["configure_command"] = default_configure_command

        if sbuild_cfg.pre_build_patches:
            sbuild_kwargs["pre_build_patches"] = sbuild_cfg.pre_build_patches
            sbuild_kwargs["pre_build_patch_strip"] = sbuild_cfg.pre_build_patch_strip
        if sbuild_cfg.extra_toolchains:
            sbuild_kwargs["extra_toolchains"] = sbuild_cfg.extra_toolchains
        if sbuild_cfg.extra_env:
            sbuild_kwargs["extra_env"] = sbuild_cfg.extra_env
        if sbuild_cfg.extra_cc_deps:
            sbuild_kwargs["extra_cc_deps"] = sbuild_cfg.extra_cc_deps
        if sbuild_cfg.config_settings:
            sbuild_kwargs["config_settings"] = sbuild_cfg.config_settings
        if sbuild_cfg.cargo_lock:
            sbuild_kwargs["cargo_lock"] = sbuild_cfg.cargo_lock
        if sbuild_cfg.rust_toolchain:
            sbuild_kwargs["rust_toolchain"] = sbuild_cfg.rust_toolchain
        if sbuild_cfg.rust_toolchain_type:
            sbuild_kwargs["rust_toolchain_type"] = sbuild_cfg.rust_toolchain_type
        if sbuild_cfg.monitor_memory:
            sbuild_kwargs["monitor_memory"] = True
        if sbuild_cfg.resource_set != "default":
            sbuild_kwargs["resource_set"] = sbuild_cfg.resource_set
        sdist_build(**sbuild_kwargs)

    for install_id, install_cfg in cfg.install_cfgs.items():
        install_kwargs = {
            "name": install_id,
            "sbuild": install_cfg.sbuild,
            "sbuild_console_scripts": install_cfg.sbuild_console_scripts or [],
            "whls": json.encode(install_cfg.whls),
        }
        if install_cfg.sbuild_console_scripts != None:
            install_kwargs["sbuild_console_scripts_override"] = True
        if install_cfg.post_install_patches:
            install_kwargs["post_install_patches"] = json.encode(install_cfg.post_install_patches)
            install_kwargs["post_install_patch_strip"] = install_cfg.post_install_patch_strip
        if install_cfg.exclude_glob:
            install_kwargs["exclude_glob"] = install_cfg.exclude_glob
        if install_cfg.extra_deps:
            install_kwargs["extra_deps"] = json.encode(install_cfg.extra_deps)
        if install_cfg.extra_data:
            install_kwargs["extra_data"] = json.encode(install_cfg.extra_data)
        if install_cfg.testonly:
            install_kwargs["package_testonly"] = True
        whl_install(**install_kwargs)

    for project_id, project_cfg in cfg.project_cfgs.items():
        uv_project(
            name = project_id,
            available_deps_json = json.encode(project_cfg.available_deps) if project_cfg.available_deps != None else "",
            build_deps_json = json.encode(project_cfg.build_deps) if project_cfg.build_deps != None else "",
            dep_to_scc = json.encode(project_cfg.dep_to_scc),
            scc_deps = json.encode(project_cfg.scc_deps),
            scc_graph = json.encode(project_cfg.scc_graph),
            testonly_packages = json.encode(project_cfg.testonly_packages),
        )

    uv_dep_groups(
        name = DEP_GROUPS_REPO,
        groups = sorted(set([
            group
            for hub_cfg in cfg.hub_cfgs.values()
            for group in hub_cfg.configurations
        ])),
    )

    for hub_id, hub_cfg in cfg.hub_cfgs.items():
        uv_hub(
            name = hub_id,
            configurations = hub_cfg.configurations,
            packages = json.encode(hub_cfg.packages),
            testonly_packages = json.encode(hub_cfg.testonly_packages),
        )

    return module_ctx.extension_metadata(reproducible = True)

_hub_tag = tag_class(
    attrs = {
        "hub_name": attr.string(mandatory = True),
    },
    doc = """Declare a named hub: a shared dependency namespace that `uv.project()` registrations bind to.""",
)

_project_tag = tag_class(
    attrs = {
        "hub_name": attr.string(
            mandatory = True,
            doc = "Name of a hub previously declared with `uv.declare_hub`.",
        ),
        "name": attr.string(
            mandatory = False,
            doc = "Override the project name; defaults to `[project].name` in `pyproject.toml`.",
        ),
        "version": attr.string(
            mandatory = False,
            doc = "Override the project version; defaults to `[project].version` in `pyproject.toml`.",
        ),
        "pyproject": attr.label(
            mandatory = True,
            doc = "The `pyproject.toml` describing this project.",
        ),
        "lock": attr.label(
            mandatory = True,
            doc = "The `uv.lock` pinning this project's dependency graph.",
        ),
        "default_build_dependencies": attr.string_list(
            mandatory = False,
            default = [
                "build",
            ],
            doc = "Requirement names resolved from the lock and injected as build tools " +
                  "for sdists that build a wheel. Only demanded when an sbuild is " +
                  "guaranteed to be selected (forced builds or sdist-only packages).",
        ),
        "include_project_dependencies": attr.bool(
            default = True,
            doc = "Whether `project.dependencies` remain available in every explicit " +
                  "dependency group. Set to false to make selected groups expose only " +
                  "their own requirements.",
        ),
    },
    doc = """Register a `pyproject.toml` + `uv.lock` pair into a hub, resolving the project's locked dependency graph.""",
)

_annotations_tag = tag_class(
    attrs = {
        "lock": attr.label(
            mandatory = True,
            doc = "The `uv.lock` these annotations apply to.",
        ),
        "src": attr.label(
            mandatory = True,
            doc = "TOML file of per-package annotations (`[package]` tables carrying `native` and/or `build-dependencies`).",
        ),
    },
    doc = """Attach per-package build annotations (native flag, extra build-dependencies) from a TOML file to a specific lock.""",
)

_override_package_tag = tag_class(
    attrs = {
        "lock": attr.label(
            mandatory = False,
            doc = "The `uv.lock` this override applies to. Omit it to apply modifications across every `uv.project()` declared by the same module.",
        ),
        "name": attr.string(mandatory = True),
        "testonly": attr.bool(
            default = False,
            doc = "Restrict this package and its generated Bazel targets to test-only consumers.",
        ),
        "version": attr.string(mandatory = False),
        "target": attr.label(
            mandatory = False,
            doc = "Full replacement: a target that substitutes for the package entirely. " +
                  "Mutually exclusive with all patch/data modification attributes.",
        ),
        "console_scripts": attr.string_dict(
            default = _CONSOLE_SCRIPTS_UNSET,
            doc = "Complete console scripts for a source-built wheel, mapping script names to module:object entry points. An explicit empty map suppresses all detected scripts.",
        ),
        "monitor_memory": attr.bool(
            default = False,
            doc = "Report approximate Linux process-tree RSS while building this package's wheel.",
        ),
        "resource_set": attr.string(
            default = "default",
            values = resource_set_values,
            doc = "Local execution resources to reserve for this package's wheel build action. " +
                  "One of bazel-lib's predefined resource sets ('mem_512m', 'mem_1g', … 'mem_32g', " +
                  "'cpu_2', 'cpu_4', 'default'). Bazel rounds a memory request up to the named " +
                  "bucket.",
        ),
        "toolchains": attr.label_list(
            default = [],
            doc = "Extra toolchain targets forwarded to the generated pep517_native_whl(...) call's `build_toolchains` list. Each target's TemplateVariableInfo make-variables become available for $(VAR) expansion in `env`; the well-known ones (CARGO, RUSTC, RUST_SYSROOT, RUST_HOST_SYSROOT, JAVA, JAVABASE, ANT_HOME, ANT_BIN_DIR) reach the build environment automatically.",
        ),
        "env": attr.string_dict(
            default = {},
            doc = "Extra environment variables merged into the build action's `env` dict. Values may reference $(VAR) make-variables sourced from extra `toolchains` listed above. Prefix an execroot-relative path with `$(EXECROOT)/` so it remains valid after the backend changes into the unpacked source tree. Omit CC/CXX/AR/LD/STRIP to use the configured C++ action tools; while CC and CXX are omitted, the toolchain's compile and link flags are passed too.",
        ),
        "cargo_lock": attr.label(
            allow_single_file = True,
            doc = "Cargo.lock for a Rust sdist that ships none. Its crates.io entries are vendored while the repository is generated and the file is placed next to the sdist's Cargo.toml before the build, so cargo builds offline. Requires a `uv.rust_toolchain()` covering the project.",
        ),
        "config_settings": attr.string_list_dict(
            default = {},
            doc = "PEP 517 `config_settings` for this package's build backend. Each key maps to a list of values: a single value reaches the backend as a string, several as a list. Keys and their meaning are defined by the backend, e.g. `{\"setup-args\": [\"-Dblas=none\"]}` for meson-python or `{\"cmake.define.FOO\": [\"1\"]}` for scikit-build-core. Applies to pure and native source builds.",
        ),
        "cc_deps": attr.label_list(
            default = [],
            doc = "CcInfo targets whose transitive headers, defines, include paths, and static archives are wired into the native sdist build (compile via CPPFLAGS, archives into the link post-object). Setuptools-backend sdists on non-MSVC toolchains only. Each label is referenced from the generated external build repository, so the target must be visible to it (e.g. `//visibility:public`).",
        ),
        "pre_build_patches": attr.label_list(
            default = [],
            allow_files = [".patch", ".diff"],
            doc = "Patch files to apply to the sdist source tree before building a wheel.",
        ),
        "pre_build_patch_strip": attr.int(
            default = 1,
            doc = "Strip count for pre-build patches (-p flag to the patch tool).",
        ),
        "post_install_patches": attr.label_list(
            default = [],
            allow_files = [".patch", ".diff"],
            doc = "Patch files to apply to the installed package after wheel unpacking. Paths are site-packages-relative.",
        ),
        "post_install_patch_strip": attr.int(
            default = 1,
            doc = "Strip count for post-install patches (-p flag to the patch tool).",
        ),
        "exclude_glob": attr.string_list(
            default = [],
            doc = "Site-packages-relative glob patterns to remove after wheel installation (e.g. 'numpy/**/tests/**').",
        ),
        "extra_deps": attr.label_list(
            default = [],
            doc = "Additional deps to add to the package's py_library target.",
        ),
        "extra_data": attr.label_list(
            default = [],
            doc = "Additional data files to add to the package's py_library target.",
        ),
    },
    doc = """Override or modify a Python package resolved from a lockfile.

Use `target` for full replacement, or use the patch/data attributes
for surgical modifications. Omitting `lock` applies modifications across all
project locks declared by the same module. Specifying `target` requires `lock`
and is mutually exclusive with all other modification attributes.""",
)

_rust_toolchain_tag = tag_class(
    attrs = {
        "toolchain": attr.label(
            mandatory = True,
            doc = "A rules_rust `current_rust_toolchain`-style target: any target exposing rules_rust's " +
                  "toolchain providers, from rules_rust, rules_rs, or a consumer alias (pass " +
                  "`toolchain_type` when `toolchain` is not a `//rust/toolchain:*` target in an external " +
                  "repository). Every sdist in scope whose build backend is maturin or setuptools-rust " +
                  "resolves cargo, rustc, target std, and host std inside the wheel action's execution " +
                  "group automatically; other sdists ignore it.",
        ),
        "toolchain_type": attr.label(
            mandatory = False,
            doc = "The rules_rust `//rust:toolchain_type` label resolved in the wheel action's execution " +
                  "group. Defaults to `//rust:toolchain_type` in `toolchain`'s repository when `toolchain` " +
                  "is a `//rust/toolchain:*` target in an external repository; required otherwise (such as " +
                  "consumer-defined aliases).",
        ),
        "lock": attr.label(
            mandatory = False,
            doc = "Scope the declaration to the `uv.project()` pinned by this `uv.lock`. Without it the " +
                  "declaration applies to every project of the module; a lock-scoped one wins for its project.",
        ),
    },
    doc = """The Rust toolchain for the sdists a module's `uv.project()` declarations build from source.

The toolchain is detected into place: the extension wires it only into builds
whose backend is maturin or setuptools-rust, so one module-wide declaration is
enough and reaches nothing else. Scope is the module (no `lock`) or one
project (`lock`); two declarations with the same scope fail. Toolchains a
single package needs beyond Rust (a JDK, Ant) go on
`uv.override_package(toolchains = ...)`.""",
)

uv = module_extension(
    implementation = _uv_impl,
    tag_classes = {
        "declare_hub": _hub_tag,
        "project": _project_tag,
        "annotate_packages": _annotations_tag,
        "override_package": _override_package_tag,
        "rust_toolchain": _rust_toolchain_tag,
    },
)
