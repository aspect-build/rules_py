"""Partial evaluation of PEP 508 `extra` markers during graph construction.

uv writes every dependency of an extra with a redundant `extra == '<name>'`
marker. An edge out of an extra pseudo-package is only ever traversed once that
extra is active, so once we know which extra an edge belongs to that clause is a
known boolean. We resolve it here rather than emitting an un-evaluable
`decide_marker`, which would later see an empty `extra` environment (the venv
name is not the extra) and wrongly drop the dependency.
"""

load("//uv/private/markers:pep508_evaluate.bzl", "evaluate", "tokenize")
load(":dep_groups.bzl", "resolve_dependency_group_specs")

def simplify_extra_marker(marker, extra):
    """Partially evaluate a marker binding the `extra` PEP 508 variable.

    Args:
        marker: The PEP 508 marker string on the edge.
        extra: The name of the active extra the edge belongs to.

    Returns:
        - `""` if the marker reduces to true.
        - `None` if it reduces to false (the clause names a different extra).
        - The residual marker string when other (e.g. platform) clauses remain.
    """
    if not marker:
        return marker
    res = evaluate(marker, env = {"extra": extra}, strict = False)
    if res == False:
        return None
    if res == True:
        return ""
    return res

def _uv_normalize(name):
    """Normalizes a package or group name the way uv does (PEP 503).

    Lowercases the name and collapses every run of `-`, `_` and `.` into a
    single `-`.
    """
    out = []
    for char in name.lower().elems():
        if char in "-_.":
            if out and out[-1] != "-":
                out.append("-")
        else:
            out.append(char)
    return "".join(out).strip("-")

def conflict_group_extra(project_name, group_name):
    """Returns the `extra` value uv's lock uses to mark a dependency group active.

    When a project declares `[tool.uv] conflicts`, `uv lock` routes every
    conflicting fork with markers over synthetic extras named
    `group-<len>-<project>-<group>`, where `<project>` is the normalized name
    of the project declaring the group and `<len>` is its length.

    Args:
        project_name: The name of the project that declares the group.
        group_name: The dependency group's name.

    Returns:
        The conflict-routing extra for the group.
    """
    project = _uv_normalize(project_name)
    return "group-{}-{}-{}".format(len(project), project, _uv_normalize(group_name))

def conflict_extra(project_name, extra_name):
    """Returns the `extra` value uv's lock uses to mark an optional extra active.

    uv names the routing extra of an optional extra the way it names the one of
    a dependency group: `extra-<len>-<project>-<extra>`.

    Args:
        project_name: The name of the project that declares the extra.
        extra_name: The optional extra's name.

    Returns:
        The conflict-routing extra for the optional extra.
    """
    project = _uv_normalize(project_name)
    return "extra-{}-{}-{}".format(len(project), project, _uv_normalize(extra_name))

def _project_name(project_data, lock_data):
    """Returns the root project name from pyproject.toml or a virtual lock root."""
    name = project_data.get("project", {}).get("name")
    if name:
        return name
    for pkg in lock_data.get("package", []):
        source = pkg.get("source", {})
        if source.get("virtual") == "." or source.get("editable") == ".":
            return pkg.get("name")
    return None

def _extra_key(package, extra):
    """Names a package and one of its extras the way uv normalizes both."""
    return (_uv_normalize(package), _uv_normalize(extra))

def _requirement_extras(spec):
    """Returns the `(package, extra)` pairs a requirement string asks for."""
    requirement = spec.split(";")[0].strip()
    opening = requirement.find("[")
    closing = requirement.find("]", opening + 1)
    if opening == -1 or closing == -1:
        return []
    package = _uv_normalize(requirement[:opening])
    return [
        _extra_key(package, extra)
        for extra in requirement[opening + 1:closing].split(",")
        if extra.strip()
    ]

def _activated_labels(specs, own, extra_labels):
    """Returns the routing labels a configuration's requirements turn on."""
    active = {} if own == "" else {own: 1}
    for spec in specs:
        for package_extra in _requirement_extras(spec):
            label = extra_labels.get(package_extra)
            if label != None:
                active[label] = 1
    return active

def conflict_group_extras(project_data, lock_data, configurations = None, include_project_dependencies = True):
    """Describes, for each configuration, how uv routes it through conflicts.

    Args:
        project_data: The parsed `pyproject.toml`.
        lock_data: The parsed `uv.lock`.
        configurations: Optional collection of configuration names being built
            (for example from `collect_activated_extras`). Configurations not
            declared in `[dependency-groups]` (such as a fallback project
            configuration or `default`) receive an empty routing extra so every
            group label evaluates to inactive (`extra == L` is false and
            `extra != L` is true).
        include_project_dependencies: Whether `project.dependencies` belong to
            every dependency group's requirements, as in `collect_activated_extras`.
            A configuration that is no group is the project itself, so they
            always belong to it.

    Returns:
        `{cfg_name: struct(extra, labels, active)}`, where `extra` is the group's own
        conflict-routing extra (or `""` when no conflict group is active for
        the configuration), `labels` is every routing extra the lockfile can
        name (one per item of its `conflicts` table) and `active` is the subset
        of them the configuration turns on: its own label and the label of every
        optional extra its requirements ask for with `pkg[extra]`. Empty when
        the lockfile declares no conflicts, since uv then writes no routing
        markers.
    """
    conflicts = lock_data.get("conflicts", [])
    if not conflicts:
        return {}

    labels = {}
    extra_labels = {}
    for conflict_set in conflicts:
        for item in conflict_set:
            if "group" in item:
                labels[conflict_group_extra(item["package"], item["group"])] = 1
            elif "extra" in item:
                label = conflict_extra(item["package"], item["extra"])
                labels[label] = 1
                extra_labels[_extra_key(item["package"], item["extra"])] = label

    if not labels:
        return {}

    project_specs = project_data.get("project", {}).get("dependencies", [])
    default_specs = []
    if include_project_dependencies:
        default_specs = project_specs

    project_name = _project_name(project_data, lock_data)
    declared_groups = project_data.get("dependency-groups", {})
    result = {}
    if project_name:
        for group_name in declared_groups:
            own = conflict_group_extra(project_name, group_name)
            result[group_name] = struct(
                extra = own,
                labels = labels,
                active = _activated_labels(
                    default_specs + resolve_dependency_group_specs(declared_groups, group_name),
                    own,
                    extra_labels,
                ),
            )

    project = struct(
        extra = "",
        labels = labels,
        active = _activated_labels(project_specs, "", extra_labels),
    )
    if configurations != None:
        for cfg in configurations:
            if cfg not in result and cfg not in declared_groups:
                result[cfg] = project
    elif not declared_groups and project_name:
        result[project_name] = project

    return result

def _bind_active_labels(marker, conflict):
    """Returns the marker with the literal of every active label replaced by the configuration's own.

    Args:
        marker: A marker that mentions `extra`.
        conflict: The configuration's entry from `conflict_group_extras`.

    Returns:
        The rewritten marker, for which binding `extra` to the configuration's
        own label decides each label by membership: `extra == L` holds exactly
        for the active ones and `extra != L` for the others. None when an
        `extra` term names no routing label of the lockfile.
    """
    tokens = tokenize(marker)
    found = False
    for i in range(len(tokens)):
        if tokens[i] != "extra":
            continue
        if i + 2 < len(tokens) and tokens[i + 1] in ("==", "!="):
            at = i + 2
        elif i >= 2 and tokens[i - 1] in ("==", "!="):
            at = i - 2
        else:
            return None
        value = tokens[at]
        label = value.strip('"') if value.startswith('"') else None
        if label == None or label not in conflict.labels:
            return None
        if label in conflict.active:
            tokens[at] = '"{}"'.format(conflict.extra)
        found = True
    return " ".join(tokens) if found else None

def simplify_conflict_markers(markers, conflict):
    """Decides uv's conflict-routing markers for one configuration.

    A configuration built for a dependency group is exactly "this group and the
    extras it asks for are active, and no other conflict item is". Each
    routing term therefore has a known value: `extra == L` holds for the
    configuration's active labels, `extra != L` for every other label, and a
    conjunction of two labels (uv's "both active" fork) holds only when both
    are active. Environment terms are left for `decide_marker`.

    Only markers whose `extra` terms all name routing labels of the lockfile
    are decided. A marker that also names a package extra (`extra == 'cuda'`)
    is returned unchanged: that label is the package's own, not a conflict
    item.

    Args:
        markers: A dictionary mapping marker strings to 1.
        conflict: The configuration's entry from `conflict_group_extras`, or
            None when the lockfile has no conflicts (the markers are returned
            unchanged).

    Returns:
        A dictionary of simplified markers; empty when every marker is false
        for the configuration, and `{"": 1}` when one of them always holds.
    """
    if conflict == None:
        return markers

    acc = {}
    for marker in markers.keys():
        bound = _bind_active_labels(marker, conflict) if marker and "extra" in marker else None
        if bound == None:
            acc[marker] = 1
            continue
        simplified = simplify_extra_marker(bound, conflict.extra)
        if simplified != None:
            acc[simplified] = 1
    return acc
