"""
Machinery specific to interacting with a pyproject.toml
"""

load("//uv/private:normalize_name.bzl", "normalize_name")
load("//uv/private/versions:versions.bzl", "find_matching_version", "version_satisfies")
load(":dep_groups.bzl", "resolve_dependency_group_specs")
load(":marker_simplify.bzl", "conflict_group_extras", "simplify_conflict_markers")

def extract_requirement_marker_pairs(projectfile, lock_id, req_string, version_map, package_versions = {}, preferred_versions = {}, fail_if_missing = True, split_versions = {}):
    """Parses a requirement string into a list of dependency-marker pairs.

    This function parses a PEP 508 requirement string (e.g.,
    "requests[security]>=2.0; python_version < '3.8'") and converts it into a
    list of pairs, where each pair contains a `Dependency` tuple and a `Marker`
    string.

    Args:
        req_string: The requirement string to parse.
        version_map: A dictionary mapping package names to their default version
            dependency tuples.
        split_versions: The versions a dependency group locks a package at,
            each under a marker, as `collect_activated_extras` decides them. A
            requirement on such a package yields every version its specifier
            admits, under that version's marker.
        fail_if_missing: If True (the default), fail when the requirement's
            package can't be located in the lockfile. If False, return an empty
            list — useful for advisory requirements like the project-level
            `default_build_dependencies`, which may legitimately be absent
            from lockfiles that ship no sdists needing the build tooling.

    Returns:
        A list of tuples, where each tuple is `(Dependency, Marker)`.
    """

    # 1. Split Requirement and Marker
    # Starlark split() often doesn't support maxsplit, so we use find() + slicing
    semicolon_idx = req_string.find(";")

    marker = ""
    if semicolon_idx != -1:
        # Extract and clean the marker
        marker_text = req_string[semicolon_idx + 1:].strip()
        if marker_text:
            marker = marker_text

        # The requirement part is everything before the semicolon
        req_part = req_string[:semicolon_idx].strip()
    else:
        req_part = req_string.strip()

    if not req_part:
        return []

    # 2. Identify end of package name within req_part
    stop_chars = {
        "[": 1,
        "=": 1,
        ">": 1,
        "<": 1,
        "!": 1,
        "~": 1,
        " ": 1,
    }

    name_end_idx = len(req_part)

    for i in range(len(req_part)):
        char = req_part[i]
        if char in stop_chars:
            name_end_idx = i
            break

    pkg_name = normalize_name(req_part[:name_end_idx])

    # 3. Extract Extras from req_part
    extras = []

    remainder = req_part[name_end_idx:]

    if remainder.startswith("["):
        close_idx = remainder.find("]")
        if close_idx != -1:
            content = remainder[1:close_idx]
            parts = content.split(",")
            for project_data in parts:
                clean_p = project_data.strip()
                if clean_p:
                    extras.append(clean_p)
            remainder = remainder[close_idx + 1:]

    # 4. Look up version
    # A group preference or default version is used only when it satisfies
    # the specifier; disjoint-marker requirements on one package need distinct
    # lockfile versions. Otherwise match against all lockfile versions, then
    # fall back to the unchecked preference.
    specifier = remainder.strip()
    split = {
        version: markers
        for version, markers in split_versions.get(pkg_name, {}).items()
        if not specifier or version_satisfies(version, specifier)
    }
    if split:
        return [
            ((lock_id, pkg_name, version, extra), _and_markers(marker, residual))
            for version, residuals in split.items()
            for residual in residuals
            for extra in ["__base__"] + extras
        ]

    known = [preferred_versions.get(pkg_name), version_map.get(pkg_name)]
    v = None
    for candidate in known:
        if candidate != None and (not specifier or version_satisfies(candidate[2], specifier)):
            v = candidate
            break
    if v == None:
        pkg_vers = package_versions.get(pkg_name, {})
        if pkg_vers:
            candidates = {
                ver: (lock_id, pkg_name, ver, "__base__")
                for ver in pkg_vers
            }
            v = find_matching_version(specifier if specifier else ">=0", candidates)
    if v == None:
        v = known[0] or known[1]
    if v == None:
        if not fail_if_missing:
            return []
        fail("Unable to resolve a default version for requirement {} in {}".format(repr(req_string), projectfile))
    else:
        lock_id, pkg_name, version, _ = v

    # 5. Construct results
    # Each result is ((name, ver, extra), marker)
    results = []

    # Base requirement
    base_dep = (lock_id, pkg_name, version, "__base__")
    results.append((base_dep, marker or ""))

    # Extras
    for e in extras:
        dep = (lock_id, pkg_name, version, e)
        results.append((dep, marker or ""))

    return results

def _and_markers(left, right):
    """Conjoins two marker strings, either of which may be empty."""
    if not left:
        return right
    if not right:
        return left
    return "({}) and ({})".format(left, right)

def _extract_lockfile_group_versions(lock_id, lock_data):
    """Extracts the versions each package is locked at per dependency group.

    uv.lock encodes in the root package's `dev-dependencies` every version a
    package takes for a group, each under the marker that selects it.

    Args:
        lock_id: The lockfile identifier used in dependency tuples.
        lock_data: The parsed content of the `uv.lock` file.

    Returns:
        A dictionary mapping normalized group names to dictionaries of
        {package_name: [(version, marker), ...]}.
    """
    result = {}
    for pkg in lock_data.get("package", []):
        if "virtual" not in pkg.get("source", {}):
            continue
        for raw_group_name, deps in pkg.get("dev-dependencies", {}).items():
            group_name = normalize_name(raw_group_name)
            for dep in deps:
                pkg_name = normalize_name(dep["name"])
                if "version" in dep:
                    result.setdefault(group_name, {}).setdefault(pkg_name, []).append((dep["version"], dep.get("marker", "")))
    return result

def _decide_group_versions(lock_id, group_versions, conflict):
    """Decides uv's conflict-routing markers for the versions a group locks.

    A package left at one version is the group's preference, as it is when
    the lock names one. A package left at several is a split: each version
    keeps the marker uv wrote for it and none is preferred, since which one
    applies depends on the environment.

    Args:
        lock_id: The lockfile identifier used in dependency tuples.
        group_versions: One group's entry from `_extract_lockfile_group_versions`.
        conflict: The group's entry from `conflict_group_extras`, or None when
            the lockfile has no conflicts.

    Returns:
        A tuple `(preferences, splits)`: `{package_name: dependency tuple}` and
        `{package_name: {version: {marker: 1}}}`.
    """
    preferences = {}
    splits = {}
    for pkg_name, locked in group_versions.items():
        left = {}
        for version, marker in locked:
            decided = simplify_conflict_markers({marker: 1}, conflict)
            if decided:
                left.setdefault(version, {}).update(decided)
        if len(left) == 1:
            preferences[pkg_name] = (lock_id, pkg_name, list(left.keys())[0], "__base__")
        elif left:
            splits[pkg_name] = left
    return preferences, splits

def _marker_clause(marker):
    """Returns a canonical conjunction clause for a marker expression."""
    return () if marker == "" else (marker,)

def _combine_marker_clause(clause, marker):
    """Conjoins a clause with an edge marker without duplicating atoms."""
    if marker == "" or marker in clause:
        return clause
    return tuple(sorted(clause + (marker,)))

def _clause_marker(clause):
    """Renders a canonical conjunction clause as a marker expression."""
    if not clause:
        return ""
    if len(clause) == 1:
        return clause[0]
    return " and ".join(["({})".format(marker) for marker in clause])

def _add_minimal_clause(clauses, candidate):
    """Adds candidate unless an existing, less restrictive clause subsumes it."""
    for existing in clauses:
        if all([marker in candidate for marker in existing]):
            return False

    for existing in [existing for existing in clauses if all([marker in existing for marker in candidate])]:
        clauses.pop(existing)
    clauses[candidate] = 1
    return True

def _prefer_group_version(dep, group_preferences):
    """Returns dep at the version the group prefers for its package, if any."""
    preferred = group_preferences.get(dep[1])
    return (dep[0], dep[1], preferred[2], dep[3]) if preferred else dep

def _propagate_clauses(group_clauses, graph, group_prefs, conflict):
    """Adds everything the graph reaches from group_clauses to it.

    Args:
        group_clauses: `{dep: {clause: 1}}`, updated in place.
        graph: The dependency graph, as returned by `build_marker_graph`.
        group_prefs: `{package_name: dependency tuple}`, the group's versions.
        conflict: The group's entry from `conflict_group_extras`, or None.

    Returns:
        Whether the walk reached a fixed point.
    """
    worklist = [
        (dep, clause)
        for dep, clauses in group_clauses.items()
        for clause in clauses
    ]

    # Every minimal clause has a simple-path witness, so one round per
    # node plus one to drain reaches the fixed point.
    for _ in range(len(graph) + 1):
        if not worklist:
            break

        next_worklist = []
        for parent_dep, parent_clause in worklist:
            if parent_clause not in group_clauses[parent_dep]:
                continue

            for next_dep, edge_markers in graph.get(parent_dep, {}).items():
                # Decide uv's conflict-routing terms for this group; an
                # edge uv never takes while the group is active is gone.
                edge_markers = simplify_conflict_markers(edge_markers, conflict)
                if not edge_markers:
                    continue

                target_dep = _prefer_group_version(next_dep, group_prefs)
                target_clauses = group_clauses.setdefault(target_dep, {})

                for edge_marker in edge_markers:
                    clause = _combine_marker_clause(parent_clause, edge_marker)
                    if _add_minimal_clause(target_clauses, clause):
                        next_worklist.append((target_dep, clause))

        worklist = next_worklist

    return not worklist

def _workspace_member_clauses(project_data, lock_data, graph, group_prefs, conflict):
    """Lists what the workspace members require, for one explicit dependency group.

    The members themselves are left out: they install nothing, and the target
    that replaces one can use `group_deps()`, so it would depend on itself. A
    member, or an extra of one, that `[tool.uv] conflicts` names doesn't count,
    since its versions can exclude those of a group.

    Args:
        project_data: The parsed content of the `pyproject.toml` file.
        lock_data: The parsed content of the `uv.lock` file.
        graph: The dependency graph, as returned by `build_marker_graph`.
        group_prefs: `{package_name: dependency tuple}`, the group's versions.
        conflict: The group's entry from `conflict_group_extras`, or None.

    Returns:
        `{dep: {clause: 1}}`. Empty if the project is not the root of the
        workspace.
    """
    members = {
        normalize_name(member): True
        for member in lock_data.get("manifest", {}).get("members", [])
    }
    project_name = normalize_name(project_data.get("project", {}).get("name", ""))
    roots = [
        normalize_name(package["name"])
        for package in lock_data.get("package", [])
        if "." in [package.get("source", {}).get("virtual"), package.get("source", {}).get("editable")]
    ]
    if project_name and project_name not in roots:
        return {}

    conflicting = {
        (normalize_name(item["package"]), item.get("extra", "__base__")): True
        for conflict_set in lock_data.get("conflicts", [])
        for item in conflict_set
        if "group" not in item
    }

    # Only the members have edges here, so the walk ends at what they require.
    member_graph = {
        dep: edges
        for dep, edges in graph.items()
        if dep[1] in members and (dep[1], "__base__") not in conflicting and (dep[1], dep[3]) not in conflicting
    }
    clauses = {
        dep: {_marker_clause(""): 1}
        for dep in member_graph
        if dep[1] not in roots and dep[3] == "__base__"
    }
    _propagate_clauses(clauses, member_graph, group_prefs, conflict)
    return {dep: dep_clauses for dep, dep_clauses in clauses.items() if dep[1] not in members}

def collect_activated_extras(
        projectfile,
        lock_id,
        project_data,
        lock_data,
        default_versions,
        graph,
        package_versions = {},
        include_project_dependencies = True):
    """Collects the set of transitively activated extras for each configuration.

    This function determines the full set of extras that are activated for each
    dependency group defined in the `pyproject.toml`. It performs a transitive
    traversal of the dependency graph to find all extras that are pulled in by
    the initial set of requirements.

    Args:
        project_data: The parsed content of the `pyproject.toml` file.
        default_versions: A dictionary mapping package names to their default
            version dependency tuples.
        graph: The dependency graph, as returned by `build_marker_graph`.
        include_project_dependencies: Whether requirements from
            `project.dependencies` and of the workspace members are included
            in every explicit dependency group. Set to false to make named
            groups expose only their own resolved requirements.

    Returns:
        A tuple containing:
        - A dictionary of configuration names.
        - A dictionary mapping each dependency to a dictionary of configurations
          that activate it, which in turn maps to a dictionary of the extra
          dependencies and their markers. The structure is:
          `{dep: {cfg: {extra_dep: {marker: 1}}}}`.
    """

    # If no dependency-groups are specified, use the lock members manifest, or just the self-list.
    # Otherwise, the requirements of the project and of the workspace members are the
    # common base of every explicit group unless the project explicitly opts out.
    # PEP 735 groups add requirements to a project; they do not replace
    # `project.dependencies`.
    if "dependency-groups" in project_data:
        dep_groups = project_data["dependency-groups"]
    else:
        dep_groups = {
            project_data["project"]["name"]: lock_data.get("manifest", {}).get("members", [
                project_data["project"]["name"],
            ]),
        }
    has_common_base = include_project_dependencies and "dependency-groups" in project_data
    default_specs = project_data.get("project", {}).get("dependencies", []) if has_common_base else []

    # {configuration: {dep: {clause: 1}}}, each an antichain of minimal
    # conjunction clauses under which dep is reachable.
    reachable_clauses = {}

    all_group_preferences = {}

    lockfile_group_versions = _extract_lockfile_group_versions(lock_id, lock_data)

    # uv's conflict-routing label for each configuration, when the lock has conflicts.
    conflict_extras = conflict_group_extras(
        project_data,
        lock_data,
        dep_groups,
        include_project_dependencies = include_project_dependencies,
    )

    for group_name in dep_groups:
        resolved_specs = default_specs + resolve_dependency_group_specs(dep_groups, group_name)

        # The lockfile's group names are normalized; look the group up the same way.
        conflict = conflict_extras.get(group_name)
        group_preferences, group_splits = _decide_group_versions(
            lock_id,
            lockfile_group_versions.get(normalize_name(group_name), {}),
            conflict,
        )

        direct_versions = {}
        for spec in resolved_specs:
            for dep, _marker in extract_requirement_marker_pairs(
                projectfile,
                lock_id,
                spec,
                default_versions,
                package_versions,
                group_preferences,
                split_versions = group_splits,
            ):
                direct_versions.setdefault(dep[1], {})[(dep[0], dep[1], dep[2], "__base__")] = 1

        for package, versions in direct_versions.items():
            if package in group_splits:
                continue
            if len(versions) == 1:
                group_preferences[package] = list(versions.keys())[0]
            elif package in group_preferences:
                group_preferences.pop(package)

        all_group_preferences[group_name] = group_preferences

        for spec in resolved_specs:
            for dep, marker in extract_requirement_marker_pairs(
                projectfile,
                lock_id,
                spec,
                default_versions,
                package_versions,
                group_preferences,
                split_versions = group_splits,
            ):
                # Note that this is the base case for the reach set walk below
                # We do this here so it's easy to handle marker expressions
                clauses = reachable_clauses.setdefault(group_name, {}).setdefault(dep, {})
                _add_minimal_clause(clauses, _marker_clause(marker))

        if has_common_base:
            for dep, member_clauses in _workspace_member_clauses(project_data, lock_data, graph, group_preferences, conflict).items():
                clauses = reachable_clauses.setdefault(group_name, {}).setdefault(dep, {})
                for clause in member_clauses:
                    _add_minimal_clause(clauses, clause)

    for group_name, group_clauses in reachable_clauses.items():
        if not _propagate_clauses(group_clauses, graph, all_group_preferences.get(group_name, {}), conflict_extras.get(group_name)):
            fail("Marker propagation did not converge for dependency group {} in {}".format(repr(group_name), projectfile))

    # Builds up {package: {configuration: {extra: {marker: 1}}}}
    activated_extras = {}
    for group_name, group_clauses in reachable_clauses.items():
        for dep, clauses in group_clauses.items():
            base = (dep[0], dep[1], dep[2], "__base__")
            activated_extras.setdefault(base, {}).setdefault(group_name, {})[dep] = {
                _clause_marker(clause): 1
                for clause in clauses
            }

    return {it: 1 for it in dep_groups}, activated_extras

def collate_versions_by_name(activated_extras):
    """Collates activated extras by package name, configuration, and version.

    This function transforms the `activated_extras` map into a more convenient
    structure that groups different versions of the same package together.

    Args:
        activated_extras: The map of activated extras, as returned by
            `collect_activated_extras`.

    Returns:
        A dictionary mapping package names to configurations, versions, and
        markers. The structure is: `{name: {config: {version: {marker: 1}}}}`.
    """
    result = {}

    for id, configs in activated_extras.items():
        (lock_id, pkg_name, pkg_version, _) = id
        for cfg, deps in configs.items():
            # Ensure path exists: result[name][cfg][version] -> {marker: 1}
            # We use setdefault chain to traverse/create the nested dicts
            version_markers = result.setdefault(pkg_name, {}).setdefault(cfg, {}).setdefault(id, {})

            # deps is {dep_triple: {marker: 1}}
            # We aggregate all markers for this version (from base and extras)
            # into the single map for this version string.
            for markers in deps.values():
                version_markers.update(markers)

    return result
