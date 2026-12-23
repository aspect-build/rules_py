"""Build-time assembly of a Python virtualenv via ctx.actions.symlink + write.

This module is the single place in rules_py that declares the files making
up a Python venv. Both `py_binary` / `py_test` (each with its own internal
venv, unless `expose_venv = True` routes them to a sibling py_venv) and
the standalone `py_venv` rule call `assemble_venv`. Exposed virtualenvs stay
physical; private virtualenvs can replace package projections with an index.

The venv shape mirrors what CPython's `python -m venv` + pip install
produces, so downstream tools (IDEs, `$VIRTUAL_ENV`-aware shells,
distutils, etc.) treat it as a real venv:

    <venv_name>/
      pyvenv.cfg
      bin/
        python                                  symlink -> py_toolchain.python
        python3                                 symlink -> python
        python3.<MAJ>.<MIN>                     symlink -> python
        python.exe                              Windows only: symlink -> python
        python*.dll, vcruntime*.dll             Windows only: symlinks to the
                                                interpreter's DLLs
        activate                                bash/zsh activation script
        <console_script>                        one per wheel-declared entry point
      lib/python<MAJ>.<MIN>/site-packages/      Lib/site-packages/ on Windows
        <name>.pth                              first-party + fallback .pth
        <top_level>                             symlink to a wheel's subdir
        <ns_pkg>/<entry>                        merged PEP 420 namespace: real
                                                <ns_pkg>/ dir, per-entry symlinks
                                                into each contributing wheel
        <dist>-<ver>.dist-info                  symlink when the wheel needs no
                                                whole-wheel fallback

On Windows those site-packages symlinks would dangle, so no top-levels or
metadata are projected: the `.pth` lists every wheel's site-packages instead.

The whole tree is declared at analysis time as individual
`ctx.actions.declare_file` / `ctx.actions.declare_symlink` outputs so
Bazel's action cache treats each piece independently (no tree-artifact
+ remote-exec materialisation surprises).
"""

load("//py/private:pyc.bzl", "compile_sourceless_module")
load("//py/private/toolchain:types.bzl", "EXEC_TOOLS_TOOLCHAIN")
load(":toolchains_resolver.bzl", "resolve_venv_toolchain")
load(":virtuals_resolvers.bzl", "enforce_collision_policy", "resolve_wheel_collisions")

# `site.addsitedir(dir)` called without `known_paths` builds that set from
# scratch via `site._init_pathinfo()`, which stats every entry already on
# `sys.path` — so N such lines cost O(N^2) stats and dominate interpreter
# startup once N reaches the hundreds.
#
# The set to reuse is the one `site.addpackage` is already holding: threaded
# down from `site.main()`, and updated in place as it appends this file's own
# plain path entries. `exec(line)` hands each line `addpackage`'s locals as
# its own, so `vars()` reaches that set directly. A set of our own would go
# stale against those plain entries and re-append a directory a wheel-root
# `.pth` also names.
#
# Deliberately per-line rather than one combined loop: the lines stay
# interleaved with the plain path entries in `imports_depset` order, so
# `sys.path` precedence is byte-for-byte what it was.
#
# `.get` keeps every line total — anything but `addpackage` as the caller
# yields `None`, and `addsitedir` rebuilds the set itself: slower, never
# wrong. Totality is load-bearing, since `addpackage` abandons the remainder
# of the file on the first line that raises.
_ADDSITEDIR_LINE = (
    "import os, sys, site; " +
    "site.addsitedir(os.path.normpath(os.path.join(" +
    "sys.prefix, \"{venv_escape}\", \"{imp}\")), " +
    "vars().get(\"known_paths\"))"
)

_WINDOWS_LONG_PATHS_MODULE = "_rules_py_windows_long_paths"

# Makes wheel-declared console scripts reachable via `subprocess.run("name", ...)`
# without loading the distutils shim on every interpreter startup.
_CONSOLE_SCRIPTS_PATH_LINE = (
    "import os, sys; _venv_bin = os.path.dirname(sys.executable); " +
    "_path = os.environ.get(\"PATH\", \"\"); " +
    "os.environ[\"PATH\"] = _path if _venv_bin in _path.split(os.pathsep) " +
    "else _venv_bin + os.pathsep + _path; del _venv_bin, _path"
)

_VIRTUAL_ENV_LINE = "import os, sys; os.environ[\"VIRTUAL_ENV\"] = sys.prefix"

def _dict_to_exports(env):
    return ["export %s=\"%s\"" % (k, v) for (k, v) in env.items()]

def _import_name(entry, wheel):
    """Return the importable top-level name, or None for metadata/data."""
    if "." not in entry:
        if entry not in wheel.top_level_dirs and entry not in wheel.namespace_top_levels:
            return None
        name = entry
    elif entry.endswith(".py"):
        name = entry[:-3]
    elif entry.endswith(".pyc"):
        name = entry[:-4]
    elif entry.endswith(".so") or entry.endswith(".pyd"):
        name = entry.split(".", 1)[0]
    else:
        return None
    return name if name and "-" not in name else None

def _source_record(source):
    path = source.short_path
    if path.startswith("../"):
        return None
    if source.is_directory:
        return "T\t" + path
    if source.extension not in ("py", "pyc", "so", "pyd") and "/" in path:
        path = path.rsplit("/", 1)[0] + "/"
    return "S\t" + path

def _symlink_record(symlink):
    return ("Q\t" if symlink.target_file.is_directory else "L\t") + symlink.path

def _root_symlink_record(symlink):
    return ("B\t" if symlink.target_file.is_directory else "A\t") + symlink.path

def _indexed_projection_plan(wheels, wheel_by_site_packages, fully_covered, projections):
    """Select safe projections and retain existing collision/.pth semantics.

    Returns:
      (retained, records): the projections that stay physical, and generator
      input rows for the rest: `W\t<import name>\t<site-packages>` per import
      entry, `M\t<metadata dir>\t<site-packages>` per metadata directory.
    """
    import_spellings = {}
    projected_pth_sites = set()
    candidate_entries = {}
    for entry, site_packages in projections.items():
        wheel = wheel_by_site_packages.get(site_packages)
        if wheel == None:
            continue

        # Metadata directories become `M` records below; they are not import
        # names.
        if entry in wheel.metadata_top_levels:
            continue
        spelling = entry if "/" not in entry else entry.split("/", 1)[0]
        name = _import_name(spelling, wheel)
        if name == None:
            if spelling.endswith(".pth"):
                projected_pth_sites.add(site_packages)
            continue
        candidate_entries[entry] = name
        if import_spellings.setdefault(name, spelling) != spelling:
            import_spellings[name] = None

    # Names a wheel still reaches through sys.path (its .pth fallback, or an
    # executable .pth it projects) can't be routed to a single owner.
    for wheel in wheels:
        site_packages = wheel.site_packages_rfpath
        if site_packages in fully_covered and site_packages not in projected_pth_sites:
            continue
        for entry, _ in wheel.tl_claims:
            name = _import_name(entry, wheel)
            if name != None:
                import_spellings[name] = None

    eligible_wheels = {}
    for entry, name in candidate_entries.items():
        site_packages = projections[entry]
        if site_packages not in fully_covered or import_spellings[name] == None:
            eligible_wheels[site_packages] = None
        elif site_packages not in eligible_wheels:
            eligible_wheels[site_packages] = True

    retained_projections = {}
    for entry, site_packages in projections.items():
        if not eligible_wheels.get(site_packages) or (
            entry not in candidate_entries and
            ("/" in entry or not (entry.endswith(".dist-info") or entry.endswith(".egg-info")))
        ):
            retained_projections[entry] = projections.pop(entry)

    records = []
    for entry, site_packages in projections.items():
        name = candidate_entries.get(entry)
        if name == None:
            records.append("M\t" + entry + "\t" + site_packages)
        else:
            records.append("W\t" + name + "\t" + site_packages)
    return retained_projections, records

def _venv_module(ctx, path, template, modules, sourceless_swaps):
    """Declares a Python module the venv generates for itself at `path` (no extension).

    It is appended to `modules`, and its colocated bytecode is declared beside
    it and recorded in `sourceless_swaps`, so a `sourceless` executable ships that in place of
    the source; it compiles only if one does. Without a compatible
    exec-tools interpreter there is no bytecode and the source ships, as
    `compile_pyc` does for every other source.

    Returns:
        The declared `.py`.
    """
    module = ctx.actions.declare_file(path + ".py")
    ctx.actions.expand_template(template = template, output = module, substitutions = {})
    bytecode = compile_sourceless_module(ctx, module, path + ".pyc")
    if bytecode != None:
        sourceless_swaps[module] = bytecode
    modules.append(module)
    return module

def add_import_roots(args, imports, listed, map_each = None, other_map_each = None, **kwargs):
    """Adds the import roots to `args`, listing `listed` first when non-empty.

    `listed` roots (the Windows wheel site-packages) are added up front and
    `other_map_each` drops them from `imports` afterwards. When `listed` is
    empty `other_map_each` is never passed, so on other platforms the
    action key is unchanged by the Windows handling.

    Args:
        args: the `ctx.actions.args()` to extend.
        imports: depset of import roots.
        listed: dict (used as an ordered set) of roots to list first.
        map_each: `map_each` for `listed` roots, and for `imports` when
            `listed` is empty; omitted when None.
        other_map_each: `map_each` for `imports` when `listed` is non-empty.
        **kwargs: forwarded to every `add_all`, e.g. `format_each`.
    """
    base = dict(kwargs)
    if map_each:
        base["map_each"] = map_each
        base["allow_closure"] = True
    if not listed:
        args.add_all(imports, **base)
        return
    args.add_all(list(listed), **base)
    args.add_all(
        imports,
        map_each = other_map_each,
        allow_closure = True,
        **kwargs
    )

def assemble_venv(
        ctx,
        *,
        venv_stem,
        py_toolchain,
        wheels,
        imports_depset,
        is_windows,
        package_collisions,
        include_system_site_packages,
        default_env,
        venv_activate_tmpl,
        site_merge_script_py,
        console_script_tmpl,
        windows_long_paths_py,
        venv_name,
        indexed_runfiles = None,
        sourceless = False):
    """Declare every file + symlink that makes up a venv for a target.

    Args:
      ctx: The rule context.
      venv_stem: Directory-name-safe stem for the venv dir. Slashes in the
        target name should be replaced by the caller (e.g. "_").
      py_toolchain: Resolved Python toolchain struct from py_semantics.
      wheels: Ordered sequence of wheel metadata structs from the venv's
        resolved dependency graph.
      imports_depset: Depset of first-party + transitive wheel import
        paths (as returned by py_library_utils.make_imports_depset).
      is_windows: Bool — whether the venv targets Windows.
      package_collisions: "error" / "warning" / "ignore" — policy applied
        when two wheels claim the same top-level (non-namespace case),
        distribution metadata entry, or console-script name.
      include_system_site_packages: Value for pyvenv.cfg's
        `include-system-site-packages` key.
      default_env: Dict of env-var name → value. Exported at the top of
        the generated activate script and unset in `deactivate`.
      venv_activate_tmpl: File or None — the activate-script template
        (usually `ctx.file._venv_activate_tmpl`); `None` skips `bin/activate`.
      site_merge_script_py: File — the site_merge.py tool source
        (usually `ctx.file._site_merge_script`). Only needed when the
        wheel graph contains a regular package needing a physical merge; the
        merge action also requires the rule to declare the (optional)
        EXEC_TOOLS_TOOLCHAIN for an exec-configuration interpreter.
      console_script_tmpl: File or None — the console-script wrapper template
        (usually `ctx.file._console_script_tmpl`); `None` skips wrappers.
      windows_long_paths_py: File — the module that lets Windows load
        extension modules from paths longer than MAX_PATH (usually
        `ctx.file._windows_long_paths`). Only installed when `is_windows`.
      venv_name: str — the venv dir basename (e.g. "." + venv_stem).
      indexed_runfiles: Optional runfiles whose paths seed indexed imports.
      sourceless: Whether this is the venv of a `sourceless` executable. Its
        declared outputs are then `sourceless_outputs`.

    Returns:
      struct with:
        bin_python: File — the venv's bin/python symlink, for launchers
            to rlocation-resolve and exec.
        sourceless_outputs: list[File] — `declared_outputs` with the venv's
          own Python modules as their colocated bytecode, for a `sourceless`
          executable that consumes this venv
        modules: list[File] — the Python modules the venv generates for itself
        sourceless_modules: list[File] — what replaces `modules` under
          `sourceless`: their colocated bytecode, or the source nothing compiled
        declared_outputs: list[File] — every declared output, ready for runfiles
            / DefaultInfo aggregation, except `activate` and `console_scripts`.
        activate: File or None — `bin/activate`.
        console_scripts: list[File] — `bin/<name>` wrappers.
    """

    resolution = resolve_wheel_collisions(
        ctx,
        wheels,
        console_scripts = console_script_tmpl != None,
    )
    enforce_collision_policy(resolution.collisions, package_collisions)
    top_level_to_site_pkgs = resolution.top_level_to_site_pkgs
    fully_covered_site_pkgs = resolution.fully_covered
    console_scripts_map = resolution.console_scripts_map
    merge_groups = resolution.merge_groups
    data_file_to_site_pkgs = resolution.data_file_to_site_pkgs
    wheel_by_site_packages = resolution.wheel_by_sp

    # Wheels whose top-level layout is known but which stay on the `.pth`
    # fallback. Their root entries — including any root `.pth` files — were
    # projected into the venv site-packages, so `_format_imp` emits a plain
    # path line. Wheels without a known layout (e.g. source-built scripts)
    # project nothing and must use `site.addsitedir`.
    known_layout_site_pkgs = resolution.known_layout_site_pkgs

    # On Windows the per-top-level site-packages symlinks dangle (see the
    # `bin/` links below), so project nothing and reach every wheel through
    # its `.pth` line instead. With nothing projected, each wheel's root
    # `.pth` files only run via `site.addsitedir`. The first sys.path entry
    # wins, whereas collision resolution lets the last wheel win, so list the
    # wheels last-first, ahead of the other import roots, as the projected
    # winners are on other platforms. Physical merges still land in the venv
    # site-packages, which precedes the `.pth` entries. Limitation: a losing
    # wheel's `.dist-info` stays visible, so `importlib.metadata` can find a
    # distribution twice; the winner is still found first.
    pth_wheel_site_pkgs = {}
    if is_windows:
        top_level_to_site_pkgs = {}
        fully_covered_site_pkgs = set()
        known_layout_site_pkgs = set()
        pth_wheel_site_pkgs = {w.site_packages_rfpath: None for w in reversed(wheels)}

    # All toolchain-derived path/flag math (runfiles escape arithmetic,
    # wheel/venv lib-dir names, pyvenv.cfg home, versioned python names,
    # bin/python target_path) is concentrated in resolve_venv_toolchain.
    tc = resolve_venv_toolchain(
        ctx,
        py_toolchain = py_toolchain,
        is_windows = is_windows,
        venv_name = venv_name,
    )
    escape = tc.escape
    venv_to_runfiles_escape = tc.venv_to_runfiles_escape
    wheel_py_ver = tc.wheel_py_ver
    site_packages_rel = tc.site_packages_rel

    declared = []  # accumulator for all outputs
    wheel_records = None
    if indexed_runfiles != None:
        top_level_to_site_pkgs, wheel_records = _indexed_projection_plan(
            wheels,
            wheel_by_site_packages,
            fully_covered_site_pkgs,
            top_level_to_site_pkgs,
        )

    # Per-top-level site-packages symlink: a relative symlink escaping from
    # site-packages up to the runfiles root, then down into the owning
    # wheel's `site_packages_rfpath`/<tl>. Works for both install_tree and
    # rules_python pip wheels (both stage content at their rfpath).
    # `/`-joined top-levels (merged namespace packages, e.g.
    # `jaraco/functools`) need one extra `..` per segment.
    # This loop runs per (binary x top-level); build the target paths from
    # a cached per-wheel prefix rather than formatting every component.
    site_packages_prefix = site_packages_rel + "/"
    target_prefix_by_sp = {}
    for tl, wheel_site_pkgs in top_level_to_site_pkgs.items():
        out = ctx.actions.declare_symlink(site_packages_prefix + tl)
        target_prefix = target_prefix_by_sp.get(wheel_site_pkgs)
        if target_prefix == None:
            target_prefix = escape + "/" + wheel_site_pkgs + "/"
            target_prefix_by_sp[wheel_site_pkgs] = target_prefix
        target_path = target_prefix + tl
        if "/" in tl:
            target_path = "../" * tl.count("/") + target_path
        ctx.actions.symlink(
            output = out,
            target_path = target_path,
        )
        declared.append(out)

    # Wheel data files (PEP 427 `.data/data/`): what a wheel installs into the
    # prefix (e.g. `share/jupyter/...`, `etc/...`) is symlinked at
    # `<venv>/<path>` back into the owning wheel's install tree, so tools that
    # discover resources via `sys.prefix/share` find them. Each entry is a
    # whole directory where one wheel owns it and a single file where wheels
    # share the directory, so contributors to a shared prefix directory union
    # instead of one shadowing the other (see `_collapse_data_projection`).
    # The install-tree root is the wheel's site-packages rfpath minus its fixed
    # `lib/<pyver>/site-packages` suffix.
    #
    # Gap: PEP 427's sibling `scripts` category is not projected. Those files
    # land in the install tree's `bin/`, which venv assembly owns.
    install_root_by_sp = {}
    for datapath, wheel_site_pkgs in data_file_to_site_pkgs.items():
        out = ctx.actions.declare_symlink(venv_name + "/" + datapath)
        install_root = install_root_by_sp.get(wheel_site_pkgs)
        if install_root == None:
            # Strip the three suffix segments rather than a `wheel_py_ver`-formatted
            # string: a record's producer need not share this venv's interpreter
            # minor, and `python3.9` vs `python3.10` differ in length, so a
            # length-based slice would silently mis-cut into the repo path.
            install_root = "/".join(wheel_site_pkgs.split("/")[:-3])
            install_root_by_sp[wheel_site_pkgs] = install_root
        target_path = (
            "../" * datapath.count("/") +
            venv_to_runfiles_escape + "/" + install_root + "/" + datapath
        )
        ctx.actions.symlink(
            output = out,
            target_path = target_path,
        )
        declared.append(out)

    # Physical merges for regular packages that span wheels or collide at the
    # top level (see
    # resolve_wheel_collisions). Each group's subtree is copied from
    # every contributing wheel into a real directory inside our
    # site-packages — the layout a flat `pip install` produces. The
    # venv's own site-packages precedes the per-wheel `.pth` entries on
    # sys.path, so the merged copy is the one Python binds the regular
    # package's `__path__` to; the per-wheel originals are shadowed.
    #
    # The merge runs as a build action under the exec-configuration
    # interpreter (same shape as WhlInstall's unpack action). Every
    # PyWheelsInfo record carries an install_tree (see providers.bzl),
    # so each contributing wheel resolves in wheel_by_site_packages.
    for group in merge_groups:
        exec_toolchain = ctx.toolchains[EXEC_TOOLS_TOOLCHAIN]
        exec_runtime = exec_toolchain.exec_runtime if exec_toolchain else None
        if exec_runtime == None:
            fail(("{}: wheels {} all contribute to the regular package `{}` — merging it " +
                  "requires an exec-configuration Python interpreter, but no `{}` toolchain " +
                  "was registered.").format(
                ctx.label,
                group.site_packages_list,
                group.root,
                EXEC_TOOLS_TOOLCHAIN,
            ))

        merged_dir = ctx.actions.declare_directory(
            "{}/{}".format(site_packages_rel, group.root),
        )
        arguments = ctx.actions.args()
        arguments.add(site_merge_script_py)
        arguments.add_all([merged_dir], expand_directories = False, before_each = "--into")
        arguments.add("--collision-policy", package_collisions)
        trees = []
        for sp in group.site_packages_list:
            tree = wheel_by_site_packages[sp].install_tree
            trees.append(tree)
            arguments.add_all(
                [tree],
                expand_directories = False,
                before_each = "--src",
                format_each = "%s/lib/{}/site-packages/{}".format(wheel_py_ver, group.root),
            )
        ctx.actions.run(
            mnemonic = "PySiteMerge",
            executable = exec_runtime.interpreter,
            toolchain = EXEC_TOOLS_TOOLCHAIN,
            arguments = [arguments],
            inputs = depset(
                direct = [site_merge_script_py] + trees,
                transitive = [exec_runtime.files],
            ),
            outputs = [merged_dir],
            execution_requirements = {
                "supports-path-mapping": "1",
            },
        )
        declared.append(merged_dir)

    # A wheel-root `.pth` shim only fires when its file sits in the venv's own
    # site-packages. Wheels that declare `top_levels` (known layout) had their
    # root entries — including any root `.pth` files — projected there by the
    # per-top-level symlink loop above, so they emit a plain path line;
    # `site.addsitedir` would re-scan the wheel root and run the shim a second
    # time. Wheels with no projected layout (console-script-only, e.g.
    # source-built scripts, or metadata-free `py_unpacked_wheel`s) fall back to
    # `site.addsitedir` so their site-packages joins sys.path and root `.pth`
    # shims run at all; the path is sys.prefix-relative to survive RBE sandbox
    # layouts.
    #
    # Static analyzers (pyright, ty) read `.pth` files without executing
    # `import` lines, so each `addsitedir` line is preceded by the same
    # directory as a plain path line. At runtime the plain line appends the
    # directory and records it in `known_paths`, so the `addsitedir` line that
    # follows only scans it for `.pth` files.
    def _format_imp(imp):
        if imp in fully_covered_site_pkgs:
            return None
        if imp.endswith("site-packages") and imp not in known_layout_site_pkgs:
            return [
                "{}/{}".format(escape, imp),
                _ADDSITEDIR_LINE.format(
                    venv_escape = venv_to_runfiles_escape,
                    imp = imp,
                ),
            ]
        return "{}/{}".format(escape, imp)

    # `imports_depset` minus the wheels already listed up front on Windows.
    def _other_root(imp):
        return None if imp in pth_wheel_site_pkgs else imp

    def _format_other_imp(imp):
        return None if imp in pth_wheel_site_pkgs else _format_imp(imp)

    # Lines that open the .pth in both physical and indexed venvs.
    startup_pth_lines = []
    modules = []
    sourceless_swaps = {}
    if is_windows:
        # Windows can't load an extension module whose path exceeds MAX_PATH,
        # as a venv's long runfiles paths often do, unless the loader gets an
        # extended-length path.
        declared.append(_venv_module(
            ctx,
            "{}/{}".format(site_packages_rel, _WINDOWS_LONG_PATHS_MODULE),
            windows_long_paths_py,
            modules,
            sourceless_swaps,
        ))
        startup_pth_lines.append("import {name}; {name}.install()".format(name = _WINDOWS_LONG_PATHS_MODULE))
    startup_pth_lines.append(_CONSOLE_SCRIPTS_PATH_LINE)
    startup_pth_lines.append(_VIRTUAL_ENV_LINE)

    site_packages_pth_file = ctx.actions.declare_file(
        "{}/{}.pth".format(site_packages_rel, venv_stem),
    )
    declared.append(site_packages_pth_file)

    if indexed_runfiles != None:
        index_file = ctx.actions.declare_file(
            site_packages_prefix + ".aspect_rules_py_import_index",
        )
        declared.extend([index_file, _venv_module(
            ctx,
            site_packages_prefix + "_aspect_rules_py_import_index",
            ctx.file._import_index_shim,
            modules,
            sourceless_swaps,
        )])

        records = ctx.actions.args()
        records.use_param_file("%s", use_always = True)
        records.set_param_file_format("multiline")
        records.add_all(startup_pth_lines, format_each = "E\t%s")
        add_import_roots(
            records,
            imports_depset,
            pth_wheel_site_pkgs,
            other_map_each = _other_root,
            format_each = "R\t%s",
        )
        records.add_all(list(fully_covered_site_pkgs), format_each = "C\t%s")
        records.add_all(list(known_layout_site_pkgs), format_each = "H\t%s")
        records.add_all(
            indexed_runfiles.files,
            map_each = _source_record,
            expand_directories = False,
            uniquify = True,
        )
        records.add_all(
            indexed_runfiles.symlinks,
            map_each = _symlink_record,
        )
        records.add_all(
            indexed_runfiles.root_symlinks,
            map_each = _root_symlink_record,
        )
        records.add_all(wheel_records)

        arguments = ctx.actions.args()
        arguments.add(ctx.file._import_index_generator)
        arguments.add(ctx.workspace_name)
        arguments.add(escape)
        arguments.add(venv_to_runfiles_escape)
        arguments.add(index_file)
        arguments.add(site_packages_pth_file)

        exec_toolchain = ctx.toolchains[EXEC_TOOLS_TOOLCHAIN]
        exec_runtime = exec_toolchain.exec_runtime if exec_toolchain else None
        if exec_runtime == None:
            fail("{}: indexed Python imports require an `{}` execution toolchain".format(
                ctx.label,
                EXEC_TOOLS_TOOLCHAIN,
            ))
        ctx.actions.run(
            mnemonic = "PyImportIndex",
            executable = exec_runtime.interpreter,
            toolchain = EXEC_TOOLS_TOOLCHAIN,
            arguments = [arguments, records],
            inputs = depset(
                direct = [ctx.file._import_index_generator],
                transitive = [exec_runtime.files],
            ),
            outputs = [index_file, site_packages_pth_file],
            execution_requirements = {"supports-path-mapping": "1"},
        )
    else:
        pth_lines = ctx.actions.args()
        pth_lines.use_param_file("%s", use_always = True)
        pth_lines.set_param_file_format("multiline")
        pth_lines.add(escape)
        pth_lines.add_all(startup_pth_lines)
        add_import_roots(
            pth_lines,
            imports_depset,
            pth_wheel_site_pkgs,
            map_each = _format_imp,
            other_map_each = _format_other_imp,
        )
        ctx.actions.write(
            output = site_packages_pth_file,
            content = pth_lines,
        )

    pyvenv_cfg = ctx.actions.declare_file("{}/pyvenv.cfg".format(venv_name))
    home_line = "home =\n" if tc.pyvenv_home == "" else "home = {}\n".format(tc.pyvenv_home)
    ctx.actions.write(
        output = pyvenv_cfg,
        content = home_line + (
            "implementation = CPython\n" +
            "version_info = {major}.{minor}.{micro}\n" +
            "include-system-site-packages = {include_system}\n" +
            "relocatable = true\n"
        ).format(
            major = py_toolchain.interpreter_version_info.major,
            minor = py_toolchain.interpreter_version_info.minor,
            micro = py_toolchain.interpreter_version_info.micro,
            include_system = str(include_system_site_packages).lower(),
        ),
    )
    declared.append(pyvenv_cfg)

    # bin/python — unresolved symlink (declare_symlink + target_path)
    # rather than declare_file + target_file: target_file lets Bazel pick
    # relative vs absolute per version (Bazel 8 rel, Bazel 9 abs), and an
    # absolute target bakes in the build-host execroot path that does not
    # exist inside an OCI container, leaving a dangling symlink. The
    # target path itself is computed by resolve_venv_toolchain.
    #
    # On Windows Bazel builds the runfiles tree's symlink from where the
    # output lives, not from the runfiles tree, so a relative target through
    # the runfiles root dangles. There the `bin/` links are file symlinks to
    # the interpreter and its DLLs instead.
    if is_windows:
        bin_python = ctx.actions.declare_file("{}/bin/python".format(venv_name))
        ctx.actions.symlink(
            output = bin_python,
            target_file = py_toolchain.python,
        )
        declared.append(bin_python)
        windows_links = dict(tc.windows_bin_links)
        for versioned_name in tc.versioned_python_names:
            windows_links[versioned_name] = py_toolchain.python
        for name, target in windows_links.items():
            sym = ctx.actions.declare_file("{}/bin/{}".format(venv_name, name))
            ctx.actions.symlink(
                output = sym,
                target_file = target,
            )
            declared.append(sym)
    else:
        bin_python = ctx.actions.declare_symlink("{}/bin/python".format(venv_name))
        ctx.actions.symlink(
            output = bin_python,
            target_path = tc.bin_python_target_path,
        )
        declared.append(bin_python)

        for versioned_name in tc.versioned_python_names:
            sym = ctx.actions.declare_symlink("{}/bin/{}".format(venv_name, versioned_name))
            ctx.actions.symlink(
                output = sym,
                target_path = "python",
            )
            declared.append(sym)

    bin_activate = None
    if venv_activate_tmpl != None:
        bin_activate = ctx.actions.declare_file("{}/bin/activate".format(venv_name))
        envvar_exports = "\n".join(_dict_to_exports(default_env)).strip()
        envvar_unsets = "\n".join(
            ["    unset {}".format(k) for k in default_env],
        )
        ctx.actions.expand_template(
            template = venv_activate_tmpl,
            output = bin_activate,
            substitutions = {
                "{{ENVVARS}}": envvar_exports,
                "{{ENVVARS_UNSET}}": envvar_unsets,
            },
            is_executable = True,
        )

    console_scripts = []
    if console_script_tmpl != None:
        for name, target in console_scripts_map.items():
            script = ctx.actions.declare_file("{}/bin/{}".format(venv_name, name))
            ctx.actions.expand_template(
                template = console_script_tmpl,
                output = script,
                substitutions = {
                    "{{name}}": name,
                    "{{module}}": target.module,
                    "{{func}}": target.func,
                },
                is_executable = True,
            )
            console_scripts.append(script)

    sourceless_outputs = [sourceless_swaps.get(f, f) for f in declared]
    return struct(
        bin_python = bin_python,
        declared_outputs = sourceless_outputs if sourceless else declared,
        sourceless_outputs = sourceless_outputs,
        modules = modules,
        sourceless_modules = [sourceless_swaps.get(m, m) for m in modules],
        activate = bin_activate,
        console_scripts = console_scripts,
    )
