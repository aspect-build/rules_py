"""Import directories for targets carrying only `@rules_python`'s `PyInfo`.

Type checks need the execroot directories behind each import root (see
`ImportDirsInfo`). rules_py targets return their own; this aspect computes it
for `@rules_python` targets, such as rules_python's `py_library` and its
pip wheels, or protobuf's `py_proto_library`, from their import roots and the
files they own.
"""

load("//py/private:import_dirs_info.bzl", "ImportDirsInfo", "get_import_dirs")
load("//py/private:lazy_closure_info.bzl", "PyLazyClosureInfo")
load("//py/private:pth.bzl", "dep_import_dirs", "own_import_dirs", "own_import_paths")
load("//py/private:py_info_interop.bzl", "RulesPythonPyInfo")

ForeignDormantTypeOwnersInfo = provider(
    doc = "Dormant `type_deps` owners reached through targets carrying only `@rules_python`'s `PyInfo`.",
    fields = {
        "owners": "depset[str] — label strings of rules_py libraries with dormant `type_deps` reached through foreign targets.",
    },
)

def _own_files(target):
    info = target[RulesPythonPyInfo]
    files = [
        f
        for field in ("direct_original_sources", "direct_pyi_files")
        for f in (getattr(info, field, None) or depset()).to_list()
    ]

    # py_proto_library has no direct sources; its outputs are the generated
    # modules.
    return files or target[DefaultInfo].files.to_list()

def _target_list_attr(rule_attr, attr_name):
    """Target elements of a list-valued dependency attribute, ignoring non-label values."""
    value = getattr(rule_attr, attr_name, None)
    if type(value) != "list":
        return []
    return [dep for dep in value if type(dep) == "Target"]

def _forwarded_actual_target(rule_attr):
    """Single Target forwarded via `actual` (scalar label or 1:1 transition).

    Non-label `actual` attributes are ignored, and 1:N split transitions are
    skipped so un-forwarded split output roots never reach `ty` as search paths.
    """
    actual = getattr(rule_attr, "actual", None)
    if type(actual) == "Target":
        return [actual]
    if type(actual) == "list" and len(actual) == 1 and type(actual[0]) == "Target":
        return actual
    return []

def _foreign_import_dirs_aspect_impl(target, ctx):
    # A rules_py target that also emits `@rules_python`'s `PyInfo` (under
    # --emit_rules_python_providers) already returns its own.
    if ImportDirsInfo in target:
        return []

    files = _own_files(target)
    imports = getattr(ctx.rule.attr, "imports", None)
    if imports != None:
        import_paths = own_import_paths(imports, ctx.workspace_name, ctx.label)
    else:
        import_paths = target[RulesPythonPyInfo].imports.to_list() + [ctx.workspace_name]

    # Each repository root is on the path, and generated files can belong to
    # another repository than the target, as a proto_library's do.
    import_paths += [f.owner.repo_name for f in files if f.owner and f.owner.repo_name]

    deps = (
        _target_list_attr(ctx.rule.attr, "deps") +
        _target_list_attr(ctx.rule.attr, "pyi_deps") +
        _target_list_attr(ctx.rule.attr, "type_deps") +
        _forwarded_actual_target(ctx.rule.attr)
    )
    dep_dirs = depset(transitive = [get_import_dirs(dep) for dep in deps])
    import_dirs = own_import_dirs(import_paths, files, ctx.workspace_name)
    if imports:
        import_dirs += dep_import_dirs(import_paths[:len(imports)], deps, ctx.workspace_name)
    owner_depsets = []
    for dep in deps:
        if PyLazyClosureInfo in dep:
            owner_depsets.append(dep[PyLazyClosureInfo].dormant_type_owners)
        elif ForeignDormantTypeOwnersInfo in dep:
            owner_depsets.append(dep[ForeignDormantTypeOwnersInfo].owners)
    return [
        ImportDirsInfo(
            import_dirs = depset(direct = import_dirs, transitive = [dep_dirs]),
            # @rules_python merges pyi_deps' import roots into `imports`.
            pyi_import_dirs = depset(),
        ),
        ForeignDormantTypeOwnersInfo(
            owners = depset(transitive = owner_depsets),
        ),
    ]

foreign_import_dirs_aspect = aspect(
    implementation = _foreign_import_dirs_aspect_impl,
    doc = "Computes `ImportDirsInfo` for targets carrying only `@rules_python`'s `PyInfo`.",
    attr_aspects = ["deps", "pyi_deps", "type_deps", "actual"],
    # rules_py targets return their own ImportDirsInfo, and their deps
    # attributes apply this aspect themselves.
    required_providers = [[RulesPythonPyInfo]],
)
