"""
Machinery specific to interacting with a pyproject.toml
"""

load("//uv/private:normalize_name.bzl", "normalize_name")
load("//uv/private/versions:versions.bzl", "find_matching_version", "version_satisfies")
load(":dep_groups.bzl", "resolve_dependency_group_specs")
load(":lockfile.bzl", "collect_package_resolution_markers", "conjoin_markers")
load(":marker_simplify.bzl", "conflict_group_extras", "simplify_conflict_markers")

def extract_requirement_marker_pairs(
        projectfile,
        lock_id,
        req_string,
        version_map,
        package_versions = {},
        preferred_versions = {},
        fail_if_missing = True,
        candidate_versions = {},
        package_resolution_markers = {}):
    """Parses a requirement string into a list of dependency-marker pairs.

    This function parses a PEP 508 requirement string (e.g.,
    "requests[security]>=2.0; python_version < '3.8'") and converts it into a
    list of pairs, where each pair contains a `Dependency` tuple and a `Marker`
    string.

    Args:
        req_string: The requirement string to parse.
        version_map: A dictionary mapping package names to their default version
            dependency tuples.
        candidate_versions: The versions a configuration locks a package at,
            each under a marker, as `collect_activated_extras` decides them. A
            requirement on such a package yields every version its specifier
            admits, under that version's marker.
        package_resolution_markers: Map of base dependency tuples to effective
            per-package resolution markers from `uv.lock`.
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
    resolved = []
    for candidate_dep, candidate_marker in candidate_versions.get(pkg_name, []):
        if not specifier or version_satisfies(candidate_dep[2], specifier):
            resolved.append((candidate_dep, conjoin_markers(marker, candidate_marker)))

    if not resolved:
        known = [preferred_versions.get(pkg_name), version_map.get(pkg_name)]
        v = None
        for candidate in known:
            if candidate != None and (not specifier or version_satisfies(candidate[2], specifier)):
                v = candidate
                break
        if v == None:
            pkg_vers = package_versions.get(pkg_name, {})
            if pkg_vers:
                matching_vers = [
                    ver
                    for ver in pkg_vers
                    if not specifier or version_satisfies(ver, specifier)
                ]
                has_res_markers = len(matching_vers) > 1 and any([
                    (lock_id, pkg_name, ver, "__base__") in package_resolution_markers
                    for ver in matching_vers
                ])
                if has_res_markers:
                    for ver in matching_vers:
                        dep = (lock_id, pkg_name, ver, "__base__")
                        resolved.append((dep, conjoin_markers(marker, package_resolution_markers.get(dep, ""))))
                else:
                    candidates = {
                        ver: (lock_id, pkg_name, ver, "__base__")
                        for ver in pkg_vers
                    }
                    v = find_matching_version(specifier if specifier else ">=0", candidates)
        if not resolved and v == None:
            v = known[0] or known[1]
        if not resolved and v == None:
            if not fail_if_missing:
                return []
            fail("Unable to resolve a default version for requirement {} in {}".format(repr(req_string), projectfile))
        elif not resolved:
            resolved.append((v, conjoin_markers(marker, package_resolution_markers.get(v, ""))))

    # 5. Construct results
    # Each result is ((name, ver, extra), marker)
    results = []
    for base_dep, eff_marker in resolved:
        lock_id, resolved_name, version, _ = base_dep

        # Base requirement
        results.append(((lock_id, resolved_name, version, "__base__"), eff_marker or ""))

        # Extras
        for e in extras:
            results.append(((lock_id, resolved_name, version, e), eff_marker or ""))

    return results

def _append_candidate(candidates, pkg_name, entry):
    entries = candidates.setdefault(pkg_name, [])
    if entry not in entries:
        entries.append(entry)

def _extract_lockfile_root_candidates(lock_id, project_name, lock_data, pkg_res_markers):
    """Extracts resolved `(dep, marker)` candidates for version-disambiguated root entries.

    Reads the root virtual or editable package's `dependencies` (for
    `project.dependencies`) and `dev-dependencies` (for `[dependency-groups]`),
    preserving every version fork and conjoining each entry's marker with any
    per-package `resolution-markers`. Entries without a `version` field are
    left to `default_versions`.

    Args:
        lock_id: The lockfile identifier used in dependency tuples.
        project_name: The project name from `pyproject.toml`, or `""` for a
            virtual workspace root without `[project]`.
        lock_data: The parsed content of the `uv.lock` file.
        pkg_res_markers: Map of base dependency tuples to effective resolution markers.

    Returns:
        A tuple `(project_candidates, group_candidates)` where
        `project_candidates` maps `{pkg_name: [(dep, marker), ...]}` and
        `group_candidates` maps `{group_name: {pkg_name: [(dep, marker), ...]}}`.
    """
    normalized_project = normalize_name(project_name) if project_name else ""
    project_candidates = {}
    group_candidates = {}
    for pkg in lock_data.get("package", []):
        source = pkg.get("source", {})
        is_project_root = bool(normalized_project) and normalize_name(pkg.get("name", "")) == normalized_project
        if "virtual" not in source and not ("editable" in source and is_project_root):
            continue
        if is_project_root:
            for dep in pkg.get("dependencies", []):
                if "version" not in dep:
                    continue
                pkg_name = normalize_name(dep["name"])
                dep_tuple = (lock_id, pkg_name, dep["version"], "__base__")
                eff_marker = conjoin_markers(dep.get("marker", ""), pkg_res_markers.get(dep_tuple, ""))
                _append_candidate(project_candidates, pkg_name, (dep_tuple, eff_marker))
        if "virtual" in source or is_project_root:
            for raw_group_name, deps in pkg.get("dev-dependencies", {}).items():
                group_name = normalize_name(raw_group_name)
                group_map = group_candidates.setdefault(group_name, {})
                for dep in deps:
                    if "version" not in dep:
                        continue
                    pkg_name = normalize_name(dep["name"])
                    dep_tuple = (lock_id, pkg_name, dep["version"], "__base__")
                    eff_marker = conjoin_markers(dep.get("marker", ""), pkg_res_markers.get(dep_tuple, ""))
                    _append_candidate(group_map, pkg_name, (dep_tuple, eff_marker))
    return project_candidates, group_candidates

def _decide_group_candidates(raw_candidates, conflict):
    """Decides uv's conflict-routing markers for a group's locked candidates.

    Drops entries whose conflict-routing marker evaluates false for this group,
    simplifies remaining routing markers, and marks a package as preferred only
    when it reduces to a single unconditional candidate.

    Args:
        raw_candidates: `{pkg_name: [(dep_tuple, marker), ...]}` before conflict
            simplification.
        conflict: The group's entry from `conflict_group_extras`, or None when
            the lockfile has no conflicts.

    Returns:
        A tuple `(candidates, preferences)` where `candidates` maps
        `{pkg_name: [(dep_tuple, marker), ...]}` and `preferences` maps
        `{pkg_name: dep_tuple}`.
    """
    candidates = {}
    preferences = {}
    for pkg_name, entries in raw_candidates.items():
        kept = []
        for dep_tuple, marker in entries:
            decided = simplify_conflict_markers({marker: 1}, conflict)
            for simplified in decided:
                entry = (dep_tuple, simplified)
                if entry not in kept:
                    kept.append(entry)
        if kept:
            candidates[pkg_name] = kept
            if len(kept) == 1 and kept[0][1] == "":
                preferences[pkg_name] = kept[0][0]
    return candidates, preferences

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
            `project.dependencies` are included in every explicit dependency
            group. Set to false to make named groups expose only their own
            resolved requirements.

    Returns:
        A tuple containing:
        - A dictionary of configuration names.
        - A dictionary mapping each dependency to a dictionary of configurations
          that activate it, which in turn maps to a dictionary of the extra
          dependencies and their markers. The structure is:
          `{dep: {cfg: {extra_dep: {marker: 1}}}}`.
    """

    # If no dependency-groups are specified, use the lock members manifest, or just the self-list.
    # Otherwise, project dependencies are the common base of every explicit group
    # unless the project explicitly opts out.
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
    default_specs = project_data.get("project", {}).get("dependencies", []) if (
        include_project_dependencies and "dependency-groups" in project_data
    ) else []

    # {configuration: {dep: {clause: 1}}}, each an antichain of minimal
    # conjunction clauses under which dep is reachable.
    reachable_clauses = {}

    all_group_preferences = {}

    pkg_res_markers = collect_package_resolution_markers(lock_id, lock_data)
    project_candidates, lockfile_group_candidates = _extract_lockfile_root_candidates(
        lock_id,
        project_data.get("project", {}).get("name", ""),
        lock_data,
        pkg_res_markers,
    )

    # uv's conflict-routing label for each configuration, when the lock has conflicts.
    conflict_extras = conflict_group_extras(
        project_data,
        lock_data,
        dep_groups,
        include_project_dependencies = include_project_dependencies,
    )

    for group_name in dep_groups:
        resolved_specs = default_specs + resolve_dependency_group_specs(dep_groups, group_name)

        raw_candidates = dict(project_candidates) if (
            include_project_dependencies and "dependency-groups" in project_data
        ) else {}
        for pkg_name, group_entries in lockfile_group_candidates.get(normalize_name(group_name), {}).items():
            existing = raw_candidates.get(pkg_name)
            if (
                existing and
                all([marker != "" for _, marker in existing]) and
                all([marker != "" for _, marker in group_entries])
            ):
                merged = list(existing)
                for entry in group_entries:
                    if entry not in merged:
                        merged.append(entry)
                raw_candidates[pkg_name] = merged
            else:
                raw_candidates[pkg_name] = group_entries

        conflict = conflict_extras.get(group_name)
        candidates, group_preferences = _decide_group_candidates(raw_candidates, conflict)

        direct_versions = {}
        direct_has_marker = {}
        for spec in resolved_specs:
            for dep, marker in extract_requirement_marker_pairs(
                projectfile,
                lock_id,
                spec,
                default_versions,
                package_versions,
                group_preferences,
                candidate_versions = candidates,
                package_resolution_markers = pkg_res_markers,
            ):
                direct_versions.setdefault(dep[1], {})[(dep[0], dep[1], dep[2], "__base__")] = 1
                if marker:
                    direct_has_marker[dep[1]] = True

        for package, versions in direct_versions.items():
            if len(versions) == 1 and not direct_has_marker.get(package):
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
                candidate_versions = candidates,
                package_resolution_markers = pkg_res_markers,
            ):
                # Note that this is the base case for the reach set walk below
                # We do this here so it's easy to handle marker expressions
                clauses = reachable_clauses.setdefault(group_name, {}).setdefault(dep, {})
                _add_minimal_clause(clauses, _marker_clause(marker))

    for group_name, group_clauses in reachable_clauses.items():
        worklist = [
            (dep, clause)
            for dep, clauses in group_clauses.items()
            for clause in clauses
        ]
        group_prefs = all_group_preferences.get(group_name, {})
        conflict = conflict_extras.get(group_name)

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

                    pkg_name = next_dep[1]
                    pref = group_prefs.get(pkg_name)
                    target_dep = next_dep
                    if pref and pref[2] != next_dep[2]:
                        target_dep = (next_dep[0], next_dep[1], pref[2], next_dep[3])

                    target_clauses = group_clauses.setdefault(target_dep, {})

                    for edge_marker in edge_markers:
                        clause = _combine_marker_clause(parent_clause, edge_marker)
                        if _add_minimal_clause(target_clauses, clause):
                            next_worklist.append((target_dep, clause))

            worklist = next_worklist

        if worklist:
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
