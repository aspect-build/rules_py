load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//uv/private/extension:projectfile.bzl", "collect_activated_extras", "extract_requirement_marker_pairs")

# Markers as `uv lock` writes them for a project `conflict-repro` whose groups
# `cpu` and `cuda` conflict, each with its own torch index.
_CPU = "group-14-conflict-repro-cpu"
_CUDA = "group-14-conflict-repro-cuda"
_TORCH_DARWIN = "(sys_platform == 'darwin' and extra == '{cpu}') or (extra == '{cpu}' and extra == '{cuda}')".format(cpu = _CPU, cuda = _CUDA)
_TORCH_CPU = "(sys_platform != 'darwin' and extra == '{cpu}') or (extra == '{cpu}' and extra == '{cuda}')".format(cpu = _CPU, cuda = _CUDA)
_TORCH_PYPI = "(extra != '{cpu}' and extra != '{cuda}') or (extra == '{cpu}' and extra == '{cuda}')".format(cpu = _CPU, cuda = _CUDA)
_TORCH_CU129 = "extra == '{cuda}'".format(cuda = _CUDA)

def _extract_requirement_marker_pairs_multi_version_no_specifier_test_impl(ctx):
    env = unittest.begin(ctx)
    result = extract_requirement_marker_pairs(
        "//:pyproject.toml",
        "proj",
        "build",
        {},
        {"build": {"1.3.0": 1, "1.4.0": 1}},
    )
    asserts.equals(env, 1, len(result))
    dep, marker = result[0]
    asserts.equals(env, ("proj", "build", "1.4.0", "__base__"), dep)
    asserts.equals(env, "", marker)
    return unittest.end(env)

extract_requirement_marker_pairs_multi_version_no_specifier_test = unittest.make(
    _extract_requirement_marker_pairs_multi_version_no_specifier_test_impl,
)

def _extract_requirement_marker_pairs_multi_version_with_specifier_test_impl(ctx):
    env = unittest.begin(ctx)
    result = extract_requirement_marker_pairs(
        "//:pyproject.toml",
        "proj",
        "build>=1.3.0,<1.4.0",
        {},
        {"build": {"1.2.0": 1, "1.3.0": 1, "1.4.0": 1}},
    )
    asserts.equals(env, 1, len(result))
    dep, marker = result[0]
    asserts.equals(env, ("proj", "build", "1.3.0", "__base__"), dep)
    asserts.equals(env, "", marker)
    return unittest.end(env)

extract_requirement_marker_pairs_multi_version_with_specifier_test = unittest.make(
    _extract_requirement_marker_pairs_multi_version_with_specifier_test_impl,
)

def _extract_requirement_marker_pairs_single_version_via_map_test_impl(ctx):
    env = unittest.begin(ctx)
    version_map = {"build": ("proj", "build", "1.2.0", "__base__")}
    result = extract_requirement_marker_pairs(
        "//:pyproject.toml",
        "proj",
        "build",
        version_map,
        {"build": {"1.2.0": 1, "1.3.0": 1}},
    )
    asserts.equals(env, 1, len(result))
    dep, marker = result[0]
    asserts.equals(env, ("proj", "build", "1.2.0", "__base__"), dep)
    asserts.equals(env, "", marker)
    return unittest.end(env)

extract_requirement_marker_pairs_single_version_via_map_test = unittest.make(
    _extract_requirement_marker_pairs_single_version_via_map_test_impl,
)

def _extract_requirement_marker_pairs_with_extras_test_impl(ctx):
    env = unittest.begin(ctx)
    result = extract_requirement_marker_pairs(
        "//:pyproject.toml",
        "proj",
        'build[extra1,extra2] >= 1.0; python_version >= "3.10"',
        {},
        {"build": {"1.0.0": 1, "1.1.0": 1}},
    )
    asserts.equals(env, 3, len(result))
    asserts.equals(env, (("proj", "build", "1.1.0", "__base__"), 'python_version >= "3.10"'), result[0])
    asserts.equals(env, (("proj", "build", "1.1.0", "extra1"), 'python_version >= "3.10"'), result[1])
    asserts.equals(env, (("proj", "build", "1.1.0", "extra2"), 'python_version >= "3.10"'), result[2])
    return unittest.end(env)

extract_requirement_marker_pairs_with_extras_test = unittest.make(
    _extract_requirement_marker_pairs_with_extras_test_impl,
)

def _extract_requirement_marker_pairs_preferred_overrides_version_map_test_impl(ctx):
    env = unittest.begin(ctx)
    version_map = {"build": ("proj", "build", "1.2.0", "__base__")}
    preferred = {"build": ("proj", "build", "1.3.0", "__base__")}
    result = extract_requirement_marker_pairs(
        "//:pyproject.toml",
        "proj",
        "build",
        version_map,
        {"build": {"1.2.0": 1, "1.3.0": 1}},
        preferred,
    )
    asserts.equals(env, 1, len(result))
    dep, _marker = result[0]
    asserts.equals(env, ("proj", "build", "1.3.0", "__base__"), dep)
    return unittest.end(env)

extract_requirement_marker_pairs_preferred_overrides_version_map_test = unittest.make(
    _extract_requirement_marker_pairs_preferred_overrides_version_map_test_impl,
)

def _extract_requirement_marker_pairs_preferred_overrides_multi_version_test_impl(ctx):
    env = unittest.begin(ctx)
    preferred = {"build": ("proj", "build", "1.3.0", "__base__")}
    result = extract_requirement_marker_pairs(
        "//:pyproject.toml",
        "proj",
        "build",
        {},
        {"build": {"1.3.0": 1, "1.4.0": 1}},
        preferred,
    )
    asserts.equals(env, 1, len(result))
    dep, _marker = result[0]
    asserts.equals(env, ("proj", "build", "1.3.0", "__base__"), dep)
    return unittest.end(env)

extract_requirement_marker_pairs_preferred_overrides_multi_version_test = unittest.make(
    _extract_requirement_marker_pairs_preferred_overrides_multi_version_test_impl,
)

def _extract_requirement_marker_pairs_preferred_satisfying_wildcard_test_impl(ctx):
    env = unittest.begin(ctx)
    preferred = {"foo": ("proj", "foo", "1.2", "__base__")}
    result = extract_requirement_marker_pairs(
        "//:pyproject.toml",
        "proj",
        "foo==1.*",
        {},
        {"foo": {"1.2": 1, "1.9": 1}},
        preferred,
    )
    asserts.equals(env, [(("proj", "foo", "1.2", "__base__"), "")], result)
    return unittest.end(env)

extract_requirement_marker_pairs_preferred_satisfying_wildcard_test = unittest.make(
    _extract_requirement_marker_pairs_preferred_satisfying_wildcard_test_impl,
)

def _extract_requirement_marker_pairs_unsatisfied_preferred_matches_lock_test_impl(ctx):
    env = unittest.begin(ctx)
    preferred = {"foo": ("proj", "foo", "2.0", "__base__")}
    result = extract_requirement_marker_pairs(
        "//:pyproject.toml",
        "proj",
        'foo<2; sys_platform != "darwin"',
        {"foo": ("proj", "foo", "2.0", "__base__")},
        {"foo": {"1.5": 1, "2.0": 1}},
        preferred,
    )
    asserts.equals(env, [(("proj", "foo", "1.5", "__base__"), 'sys_platform != "darwin"')], result)
    return unittest.end(env)

extract_requirement_marker_pairs_unsatisfied_preferred_matches_lock_test = unittest.make(
    _extract_requirement_marker_pairs_unsatisfied_preferred_matches_lock_test_impl,
)

def _extract_requirement_marker_pairs_unsatisfied_single_version_falls_back_test_impl(ctx):
    env = unittest.begin(ctx)
    result = extract_requirement_marker_pairs(
        "//:pyproject.toml",
        "proj",
        "foo>=2",
        {"foo": ("proj", "foo", "1.9", "__base__")},
        {"foo": {"1.9": 1}},
    )
    asserts.equals(env, [(("proj", "foo", "1.9", "__base__"), "")], result)
    return unittest.end(env)

extract_requirement_marker_pairs_unsatisfied_single_version_falls_back_test = unittest.make(
    _extract_requirement_marker_pairs_unsatisfied_single_version_falls_back_test_impl,
)

def _collect_activated_extras_transitive_remap_test_impl(ctx):
    env = unittest.begin(ctx)
    project_data = {
        "project": {"name": "test_project"},
        "dependency-groups": {
            "group_a": ["build", "packaging==24.0"],
            "group_b": ["build", "packaging==21.3"],
        },
    }
    lock_data = {
        "manifest": {"members": ["test_project"]},
        "package": [
            {
                "name": "test_project",
                "version": "0.0.0",
                "source": {"virtual": "."},
                "dev-dependencies": {
                    "group_a": [
                        {"name": "build", "version": "1.4.3"},
                        {"name": "packaging", "version": "24.0"},
                    ],
                    "group_b": [
                        {"name": "build", "version": "1.3.0"},
                        {"name": "packaging", "version": "21.3"},
                    ],
                },
            },
        ],
    }
    graph = {
        ("lock", "build", "1.4.3", "__base__"): {
            ("lock", "packaging", "24.0", "__base__"): {"": 1},
        },
        ("lock", "build", "1.3.0", "__base__"): {
            ("lock", "packaging", "21.3", "__base__"): {"": 1},
        },
        ("lock", "packaging", "24.0", "__base__"): {},
        ("lock", "packaging", "21.3", "__base__"): {},
    }
    default_versions = {}
    package_versions = {
        "build": {"1.3.0": 1, "1.4.3": 1},
        "packaging": {"21.3": 1, "24.0": 1},
    }

    _cfg_names, activated_extras = collect_activated_extras(
        "//:pyproject.toml",
        "lock",
        project_data,
        lock_data,
        default_versions,
        graph,
        package_versions,
    )

    build_143 = ("lock", "build", "1.4.3", "__base__")
    build_130 = ("lock", "build", "1.3.0", "__base__")
    base_24 = ("lock", "packaging", "24.0", "__base__")
    base_21 = ("lock", "packaging", "21.3", "__base__")

    asserts.true(env, build_143 in activated_extras)
    asserts.true(env, "group_a" in activated_extras[build_143])
    asserts.false(env, "group_a" in activated_extras.get(build_130, {}))
    asserts.true(env, base_24 in activated_extras)
    asserts.true(env, "group_a" in activated_extras[base_24])
    asserts.false(env, "group_a" in activated_extras.get(base_21, {}))

    # group_b should use build==1.3.0 and packaging==21.3
    asserts.true(env, build_130 in activated_extras)
    asserts.true(env, "group_b" in activated_extras[build_130])
    asserts.false(env, "group_b" in activated_extras.get(build_143, {}))
    asserts.true(env, base_21 in activated_extras)
    asserts.true(env, "group_b" in activated_extras[base_21])
    asserts.false(env, "group_b" in activated_extras.get(base_24, {}))

    return unittest.end(env)

collect_activated_extras_transitive_remap_test = unittest.make(
    _collect_activated_extras_transitive_remap_test_impl,
)

def _collect_activated_extras_keeps_project_dependencies_in_groups_test_impl(ctx):
    """Dependency groups don't replace project dependencies through their existence."""
    env = unittest.begin(ctx)
    project_data = {
        "project": {
            "name": "test_project",
            "dependencies": ["base"],
        },
        "dependency-groups": {
            "prod": ["runtime"],
            "dev": [
                {"include-group": "prod"},
                "devtool",
            ],
        },
    }
    default_versions = {
        name: ("lock", name, "1.0.0", "__base__")
        for name in ["base", "runtime", "devtool"]
    }
    graph = {
        ("lock", name, "1.0.0", "__base__"): {}
        for name in ["base", "runtime", "devtool"]
    }

    configuration_names, activated_extras = collect_activated_extras(
        "//:pyproject.toml",
        "lock",
        project_data,
        {"package": []},
        default_versions,
        graph,
    )

    base = ("lock", "base", "1.0.0", "__base__")
    runtime = ("lock", "runtime", "1.0.0", "__base__")
    devtool = ("lock", "devtool", "1.0.0", "__base__")

    asserts.equals(env, {"prod": 1, "dev": 1}, configuration_names)
    asserts.true(env, "prod" in activated_extras[base])
    asserts.true(env, "dev" in activated_extras[base])
    asserts.true(env, "prod" in activated_extras[runtime])
    asserts.true(env, "dev" in activated_extras[runtime])
    asserts.false(env, "prod" in activated_extras[devtool])
    asserts.true(env, "dev" in activated_extras[devtool])

    _configuration_names, group_only_extras = collect_activated_extras(
        "//:pyproject.toml",
        "lock",
        project_data,
        {"package": []},
        default_versions,
        graph,
        include_project_dependencies = False,
    )

    asserts.false(env, base in group_only_extras)
    asserts.true(env, "prod" in group_only_extras[runtime])
    asserts.true(env, "dev" in group_only_extras[runtime])
    asserts.false(env, "prod" in group_only_extras[devtool])
    asserts.true(env, "dev" in group_only_extras[devtool])

    return unittest.end(env)

collect_activated_extras_keeps_project_dependencies_in_groups_test = unittest.make(
    _collect_activated_extras_keeps_project_dependencies_in_groups_test_impl,
)

def _collect_activated_extras_keeps_workspace_members_in_groups_test_impl(ctx):
    """Dependency groups don't drop what the workspace members need."""
    env = unittest.begin(ctx)
    root = {"name": "test-project", "source": {"virtual": "."}}
    lock_data = {
        "manifest": {"members": ["clashing-member", "member", "other-member", "test-project"]},
        "conflicts": [
            [{"package": "clashing-member"}, {"package": "test-project", "group": "dev"}],
            [{"package": "other-member", "extra": "clashing"}, {"package": "test-project", "group": "dev"}],
        ],
        "package": [root, {"name": "member", "source": {"virtual": "member"}}],
    }
    names = ["test_project", "clashing_member", "clashing_dep", "member", "member_dep", "other_member", "other_dep", "extra_dep", "nested_extra_dep", "transitive", "devtool"]
    default_versions = {name: ("lock", name, "1.0.0", "__base__") for name in names}
    for extra in ["clashing", "extra", "nested"]:
        default_versions["other_member[{}]".format(extra)] = ("lock", "other_member", "1.0.0", extra)
    graph = {dep: {} for dep in default_versions.values()}
    for parent, child, marker in [
        ("clashing_member", "clashing_dep", ""),
        ("member", "member_dep", "sys_platform == 'linux'"),
        ("member", "other_member", ""),
        ("member", "other_member[clashing]", ""),
        ("member", "other_member[extra]", "sys_platform == 'win32'"),
        ("other_member", "other_dep", ""),
        ("other_member[clashing]", "clashing_dep", ""),
        ("other_member[extra]", "extra_dep", ""),
        ("other_member[extra]", "other_member[nested]", ""),
        ("other_member[nested]", "nested_extra_dep", ""),
        ("member_dep", "transitive", ""),
    ]:
        graph[default_versions[parent]][default_versions[child]] = {marker: 1}

    def _packages(project = {"name": "test-project"}, lock_data = lock_data, groups = {"dev": ["devtool"]}, **kwargs):
        _configuration_names, activated_extras = collect_activated_extras(
            "//:pyproject.toml",
            "lock",
            {"project": project, "dependency-groups": groups} if project else {"dependency-groups": groups},
            lock_data,
            default_versions,
            graph,
            **kwargs
        )
        return {
            dep[1]: list(activations["dev"][dep])
            for dep, activations in activated_extras.items()
        }

    member_needs = {
        "devtool": [""],
        "extra_dep": ["sys_platform == 'win32'"],
        "member_dep": ["sys_platform == 'linux'"],
        "nested_extra_dep": ["sys_platform == 'win32'"],
        "other_dep": [""],
        "transitive": ["sys_platform == 'linux'"],
    }
    asserts.equals(env, member_needs, _packages())
    asserts.equals(env, {"devtool": [""]}, _packages(include_project_dependencies = False))

    # A project can still name a member itself.
    asserts.equals(
        env,
        member_needs | {"other_member": [""]},
        _packages(project = {"name": "test-project", "dependencies": ["other-member"]}),
    )

    # The pyproject.toml of a member, with the lock of the workspace.
    asserts.equals(env, {"devtool": [""]}, _packages(project = {"name": "member"}))

    # A workspace whose root is no project.
    asserts.equals(env, member_needs, _packages(project = None, lock_data = lock_data | {"package": []}))

    return unittest.end(env)

collect_activated_extras_keeps_workspace_members_in_groups_test = unittest.make(
    _collect_activated_extras_keeps_workspace_members_in_groups_test_impl,
)

def _collect_activated_extras_project_dependencies_hyphenated_conflict_group_test_impl(ctx):
    """A hyphenated conflicting group resolves its locked version against a base range."""
    env = unittest.begin(ctx)
    project_data = {
        "project": {
            "name": "test_project",
            "dependencies": ["packaging>=21.0"],
        },
        "dependency-groups": {
            "old-group": ["packaging==21.3"],
            "new-group": ["packaging==24.0"],
        },
    }
    lock_data = {
        "package": [
            {
                "name": "test_project",
                "version": "0.0.0",
                "source": {"virtual": "."},
                "dev-dependencies": {
                    "old-group": [{"name": "packaging", "version": "21.3"}],
                    "new-group": [{"name": "packaging", "version": "24.0"}],
                },
            },
        ],
    }
    pkg_21 = ("lock", "packaging", "21.3", "__base__")
    pkg_24 = ("lock", "packaging", "24.0", "__base__")
    graph = {
        pkg_21: {},
        pkg_24: {},
    }
    package_versions = {
        "packaging": {"21.3": 1, "24.0": 1},
    }

    _cfgs, activated_extras = collect_activated_extras(
        "//:pyproject.toml",
        "lock",
        project_data,
        lock_data,
        {},
        graph,
        package_versions,
    )

    asserts.true(env, "old-group" in activated_extras[pkg_21])
    asserts.false(env, "old-group" in activated_extras.get(pkg_24, {}))
    asserts.true(env, "new-group" in activated_extras[pkg_24])
    asserts.false(env, "new-group" in activated_extras.get(pkg_21, {}))

    return unittest.end(env)

collect_activated_extras_project_dependencies_hyphenated_conflict_group_test = unittest.make(
    _collect_activated_extras_project_dependencies_hyphenated_conflict_group_test_impl,
)

def _collect_activated_extras_project_dependencies_preserve_markers_test_impl(ctx):
    """Markers on project.dependencies propagate transitively inside explicit groups."""
    env = unittest.begin(ctx)
    linux = "sys_platform == 'linux'"
    project_data = {
        "project": {
            "name": "test_project",
            "dependencies": ["base; " + linux],
        },
        "dependency-groups": {
            "dev": ["devtool"],
        },
    }
    base = ("lock", "base", "1.0.0", "__base__")
    leaf = ("lock", "leaf", "1.0.0", "__base__")
    devtool = ("lock", "devtool", "1.0.0", "__base__")
    default_versions = {
        "base": base,
        "leaf": leaf,
        "devtool": devtool,
    }
    graph = {
        base: {leaf: {"": 1}},
        leaf: {},
        devtool: {},
    }

    _cfgs, activated_extras = collect_activated_extras(
        "//:pyproject.toml",
        "lock",
        project_data,
        {"package": []},
        default_versions,
        graph,
    )

    asserts.equals(env, {linux: 1}, activated_extras[base]["dev"][base])
    asserts.equals(env, {linux: 1}, activated_extras[leaf]["dev"][leaf])
    asserts.equals(env, {"": 1}, activated_extras[devtool]["dev"][devtool])

    return unittest.end(env)

collect_activated_extras_project_dependencies_preserve_markers_test = unittest.make(
    _collect_activated_extras_project_dependencies_preserve_markers_test_impl,
)

def _collect_activated_extras_platform_split_transitive_markers_test_impl(ctx):
    env = unittest.begin(ctx)
    darwin = 'sys_platform == "darwin"'
    not_darwin = 'sys_platform != "darwin"'

    # The transitive edges are unconditional because their platform markers are
    # redundant with the direct requirements. The traversal must carry those
    # direct markers forward rather than making both transitive versions global.
    project_data = {
        "project": {"name": "test_project"},
        "dependency-groups": {
            "default": [
                "platform-parent==1.0; {}".format(darwin),
                "platform-parent==2.0; {}".format(not_darwin),
            ],
        },
    }
    lock_data = {
        "package": [
            {
                "name": "test_project",
                "source": {"virtual": "."},
                "dev-dependencies": {
                    "default": [
                        {"name": "platform-parent", "version": "1.0"},
                        {"name": "platform-parent", "version": "2.0"},
                    ],
                },
            },
        ],
    }
    parent_1 = ("lock", "platform_parent", "1.0", "__base__")
    parent_2 = ("lock", "platform_parent", "2.0", "__base__")
    transitive_1 = ("lock", "transitive_dep", "1.0", "__base__")
    transitive_2 = ("lock", "transitive_dep", "2.0", "__base__")
    graph = {
        parent_1: {transitive_1: {"": 1}},
        parent_2: {transitive_2: {"": 1}},
        transitive_1: {},
        transitive_2: {},
    }

    _cfg_names, activated_extras = collect_activated_extras(
        "//:pyproject.toml",
        "lock",
        project_data,
        lock_data,
        {},
        graph,
        {
            "platform_parent": {"1.0": 1, "2.0": 1},
            "transitive_dep": {"1.0": 1, "2.0": 1},
        },
    )

    asserts.equals(env, {darwin: 1}, activated_extras[transitive_1]["default"][transitive_1])
    asserts.equals(env, {not_darwin: 1}, activated_extras[transitive_2]["default"][transitive_2])
    return unittest.end(env)

collect_activated_extras_platform_split_transitive_markers_test = unittest.make(
    _collect_activated_extras_platform_split_transitive_markers_test_impl,
)

def _collect_activated_extras_conditional_cycle_test_impl(ctx):
    env = unittest.begin(ctx)
    root_marker = 'sys_platform == "linux"'
    edge_marker = 'python_version < "3.13"'
    cycle_marker = 'platform_python_implementation == "CPython"'
    project_data = {
        "project": {"name": "test_project"},
        "dependency-groups": {
            "default": ["package-a==1.0; {}".format(root_marker)],
        },
    }
    package_a = ("lock", "package_a", "1.0", "__base__")
    package_b = ("lock", "package_b", "1.0", "__base__")
    graph = {
        package_a: {package_b: {edge_marker: 1}},
        package_b: {package_a: {cycle_marker: 1}},
    }

    _cfg_names, activated_extras = collect_activated_extras(
        "//:pyproject.toml",
        "lock",
        project_data,
        {},
        {},
        graph,
        {
            "package_a": {"1.0": 1},
            "package_b": {"1.0": 1},
        },
    )

    asserts.equals(env, {root_marker: 1}, activated_extras[package_a]["default"][package_a])
    asserts.equals(
        env,
        {"({}) and ({})".format(edge_marker, root_marker): 1},
        activated_extras[package_b]["default"][package_b],
    )
    return unittest.end(env)

collect_activated_extras_conditional_cycle_test = unittest.make(
    _collect_activated_extras_conditional_cycle_test_impl,
)

def _collect_activated_extras_clause_rendering_collision_test_impl(ctx):
    env = unittest.begin(ctx)
    a = 'python_version < "3.13"'
    b = 'sys_platform == "linux"'
    rendered = "({}) and ({})".format(a, b)
    project_data = {
        "project": {"name": "test_project"},
        "dependency-groups": {
            "default": [
                "split-parent==1.0; {}".format(a),
                "paren-parent==1.0",
                "plain-parent==1.0",
            ],
        },
    }
    split_parent = ("lock", "split_parent", "1.0", "__base__")
    paren_parent = ("lock", "paren_parent", "1.0", "__base__")
    plain_parent = ("lock", "plain_parent", "1.0", "__base__")
    leaf = ("lock", "leaf", "1.0", "__base__")
    graph = {
        split_parent: {leaf: {b: 1}},
        paren_parent: {leaf: {rendered: 1}},
        plain_parent: {leaf: {"": 1}},
        leaf: {},
    }

    _cfg_names, activated_extras = collect_activated_extras(
        "//:pyproject.toml",
        "lock",
        project_data,
        {},
        {},
        graph,
        {
            "split_parent": {"1.0": 1},
            "paren_parent": {"1.0": 1},
            "plain_parent": {"1.0": 1},
            "leaf": {"1.0": 1},
        },
    )

    asserts.equals(env, {"": 1}, activated_extras[leaf]["default"][leaf])
    return unittest.end(env)

collect_activated_extras_clause_rendering_collision_test = unittest.make(
    _collect_activated_extras_clause_rendering_collision_test_impl,
)

def _conflict_torch_fixture():
    """Two conflicting groups, each with its own torch index, reaching torch
    both directly and through a workspace member `lib`, as `uv lock` writes
    it."""
    project_data = {
        "project": {"name": "conflict-repro"},
        "dependency-groups": {
            "cpu": ["lib", "torch==2.9.1"],
            "cuda": ["lib", "torch==2.9.1"],
        },
    }
    lock_data = {
        "conflicts": [[
            {"package": "conflict-repro", "group": "cpu"},
            {"package": "conflict-repro", "group": "cuda"},
        ]],
        "package": [
            {
                "name": "conflict-repro",
                "version": "0.0.0",
                "source": {"virtual": "."},
                "dev-dependencies": {
                    "cpu": [
                        {"name": "lib", "version": "0.1.0"},
                        {"name": "torch", "version": "2.9.1", "marker": _TORCH_DARWIN},
                        {"name": "torch", "version": "2.9.1+cpu", "marker": _TORCH_CPU},
                    ],
                    "cuda": [
                        {"name": "lib", "version": "0.1.0"},
                        {"name": "torch", "version": "2.9.1+cu129"},
                    ],
                },
            },
        ],
    }
    lib = ("lock", "lib", "0.1.0", "__base__")
    torch_darwin = ("lock", "torch", "2.9.1", "__base__")
    torch_cpu = ("lock", "torch", "2.9.1+cpu", "__base__")
    torch_cu129 = ("lock", "torch", "2.9.1+cu129", "__base__")
    graph = {
        lib: {
            torch_darwin: {_TORCH_DARWIN: 1, _TORCH_PYPI: 1},
            torch_cpu: {_TORCH_CPU: 1},
            torch_cu129: {_TORCH_CU129: 1},
        },
        torch_darwin: {},
        torch_cpu: {},
        torch_cu129: {},
    }
    return struct(
        project_data = project_data,
        lock_data = lock_data,
        graph = graph,
        default_versions = {"lib": lib},
        package_versions = {
            "lib": {"0.1.0": 1},
            "torch": {"2.9.1": 1, "2.9.1+cpu": 1, "2.9.1+cu129": 1},
        },
        torch_darwin = torch_darwin,
        torch_cpu = torch_cpu,
        torch_cu129 = torch_cu129,
    )

def _collect_activated_extras_conflict_groups_test_impl(ctx):
    env = unittest.begin(ctx)
    fx = _conflict_torch_fixture()

    _cfg_names, activated_extras = collect_activated_extras(
        "//:pyproject.toml",
        "lock",
        fx.project_data,
        fx.lock_data,
        fx.default_versions,
        fx.graph,
        fx.package_versions,
    )

    def markers(dep, group):
        return activated_extras.get(dep, {}).get(group, {}).get(dep)

    # Each group reaches only the torch of its own index: the routing terms
    # of the other group's entries are decided false, never left for build
    # time.
    asserts.equals(env, None, markers(fx.torch_cu129, "cpu"))

    asserts.equals(env, {"": 1}, markers(fx.torch_cu129, "cuda"))
    asserts.equals(env, None, markers(fx.torch_darwin, "cuda"))
    asserts.equals(env, None, markers(fx.torch_cpu, "cuda"))

    return unittest.end(env)

collect_activated_extras_conflict_groups_test = unittest.make(
    _collect_activated_extras_conflict_groups_test_impl,
)

def _collect_activated_extras_conflict_platform_split_test_impl(ctx):
    """A conflicting group that locks a package at one version per platform keeps each under its own marker."""
    env = unittest.begin(ctx)
    fx = _conflict_torch_fixture()

    _cfg_names, activated_extras = collect_activated_extras(
        "//:pyproject.toml",
        "lock",
        fx.project_data,
        fx.lock_data,
        fx.default_versions,
        fx.graph,
        fx.package_versions,
    )

    def markers(dep, group):
        return activated_extras.get(dep, {}).get(group, {}).get(dep)

    asserts.equals(env, {'(sys_platform == "darwin")': 1}, markers(fx.torch_darwin, "cpu"))
    asserts.equals(env, {'(sys_platform != "darwin")': 1}, markers(fx.torch_cpu, "cpu"))
    asserts.equals(env, None, markers(fx.torch_cu129, "cpu"))

    return unittest.end(env)

collect_activated_extras_conflict_platform_split_test = unittest.make(
    _collect_activated_extras_conflict_platform_split_test_impl,
)

def _conflict_extra_six_fixture():
    """Two conflicting optional extras that lock six at different versions, as
    `uv lock` writes it: a group reaches one fork through `forks[six-old]`
    and the other through `html5lib`."""
    project_data = {
        "project": {
            "name": "forks",
            "optional-dependencies": {
                "six-new": ["html5lib==1.1", "six==1.16.0"],
                "six-old": ["html5lib==1.1", "six==1.15.0"],
            },
        },
        "dependency-groups": {
            "with-old": ["forks[six-old]"],
            "plain": ["html5lib==1.1"],
        },
    }
    old_edge = "extra == 'extra-5-forks-six-old'"
    default_edge = "extra == 'extra-5-forks-six-new' or extra != 'extra-5-forks-six-old'"
    lock_data = {
        "conflicts": [[
            {"package": "forks", "extra": "six-new"},
            {"package": "forks", "extra": "six-old"},
        ]],
        "package": [
            {
                "name": "forks",
                "version": "0.0.0",
                "source": {"virtual": "."},
                "dev-dependencies": {
                    "with-old": [
                        {"name": "forks"},
                        {"name": "forks", "extra": ["six-old"], "marker": old_edge},
                    ],
                    "plain": [
                        {"name": "html5lib", "version": "1.1"},
                    ],
                },
            },
        ],
    }
    forks = ("lock", "forks", "0.0.0", "__base__")
    forks_old = ("lock", "forks", "0.0.0", "six-old")
    html5lib = ("lock", "html5lib", "1.1", "__base__")
    six_old = ("lock", "six", "1.15.0", "__base__")
    six_new = ("lock", "six", "1.16.0", "__base__")
    graph = {
        forks: {},
        forks_old: {html5lib: {"": 1}, six_old: {"": 1}},
        html5lib: {
            six_old: {old_edge: 1},
            six_new: {default_edge: 1},
        },
        six_old: {},
        six_new: {},
    }
    return struct(
        project_data = project_data,
        lock_data = lock_data,
        graph = graph,
        default_versions = {"forks": forks, "html5lib": html5lib},
        package_versions = {
            "forks": {"0.0.0": 1},
            "html5lib": {"1.1": 1},
            "six": {"1.15.0": 1, "1.16.0": 1},
        },
        six_old = six_old,
        six_new = six_new,
        html5lib = html5lib,
    )

def _collect_activated_extras_conflict_extra_fork_test_impl(ctx):
    """A group that turns on a conflicting extra reaches that extra's fork, and only that one."""
    env = unittest.begin(ctx)
    fx = _conflict_extra_six_fixture()

    _cfg_names, activated_extras = collect_activated_extras(
        "//:pyproject.toml",
        "lock",
        fx.project_data,
        fx.lock_data,
        fx.default_versions,
        fx.graph,
        fx.package_versions,
    )

    def markers(dep, group):
        return activated_extras.get(dep, {}).get(group, {}).get(dep)

    asserts.equals(env, {"": 1}, markers(fx.six_old, "with-old"))
    asserts.equals(env, None, markers(fx.six_new, "with-old"))

    asserts.equals(env, {"": 1}, markers(fx.six_new, "plain"))
    asserts.equals(env, None, markers(fx.six_old, "plain"))

    return unittest.end(env)

collect_activated_extras_conflict_extra_fork_test = unittest.make(
    _collect_activated_extras_conflict_extra_fork_test_impl,
)

def _conflict_extra_six_project_fixture(group = None):
    """The two extras of `_conflict_extra_six_fixture` with the fork of each one
    and the default one resolving apart, reached from the main dependencies of
    the project and, for `group`, from that dependency group."""
    fx = _conflict_extra_six_fixture()
    project = dict(fx.project_data["project"], dependencies = ["forks[six-old]"])
    html5lib_locked = {"name": "html5lib", "version": "1.1"}
    root = {k: v for k, v in fx.lock_data["package"][0].items() if k != "dev-dependencies"}
    root["dependencies"] = [html5lib_locked]
    project_data = {"project": project}
    if group != None:
        project_data["dependency-groups"] = {group: ["html5lib==1.1"]}
        root["dev-dependencies"] = {group: [dict(html5lib_locked)]}
    forks = ("lock", "forks", "0.0.0", "__base__")
    six_default = ("lock", "six", "1.17.0", "__base__")
    graph = dict(fx.graph)
    graph[forks] = {fx.html5lib: {"": 1}}
    graph[fx.html5lib] = {
        fx.six_old: {"extra == 'extra-5-forks-six-old'": 1},
        fx.six_new: {"extra == 'extra-5-forks-six-new'": 1},
        six_default: {"extra != 'extra-5-forks-six-new' and extra != 'extra-5-forks-six-old'": 1},
    }
    graph[six_default] = {}
    return struct(
        project_data = project_data,
        lock_data = dict(fx.lock_data, package = [root]),
        graph = graph,
        default_versions = fx.default_versions,
        package_versions = dict(fx.package_versions, six = {"1.15.0": 1, "1.16.0": 1, "1.17.0": 1}),
        six_old = fx.six_old,
        six_new = fx.six_new,
        six_default = six_default,
    )

def _collect_activated_extras_of(fx, configuration, **kwargs):
    """Returns the markers each dependency of `fx` is reached under in `configuration`."""
    _cfg_names, activated_extras = collect_activated_extras(
        "//:pyproject.toml",
        "lock",
        fx.project_data,
        fx.lock_data,
        fx.default_versions,
        fx.graph,
        fx.package_versions,
        **kwargs
    )

    def markers(dep):
        return activated_extras.get(dep, {}).get(configuration, {}).get(dep)

    return markers

def _collect_activated_extras_conflict_project_extra_test_impl(ctx):
    """A project without dependency groups reaches the fork of the extra its main dependencies turn on."""
    env = unittest.begin(ctx)
    fx = _conflict_extra_six_project_fixture()
    markers = _collect_activated_extras_of(fx, "forks")

    asserts.equals(env, {"": 1}, markers(fx.six_old))
    asserts.equals(env, None, markers(fx.six_new))
    asserts.equals(env, None, markers(fx.six_default))

    return unittest.end(env)

collect_activated_extras_conflict_project_extra_test = unittest.make(
    _collect_activated_extras_conflict_project_extra_test_impl,
)

def _collect_activated_extras_conflict_project_dependencies_test_impl(ctx):
    """A group turns on the extras of `project.dependencies` only while it includes them."""
    env = unittest.begin(ctx)
    fx = _conflict_extra_six_project_fixture("tools")

    with_project = _collect_activated_extras_of(fx, "tools")
    asserts.equals(env, {"": 1}, with_project(fx.six_old))
    asserts.equals(env, None, with_project(fx.six_new))
    asserts.equals(env, None, with_project(fx.six_default))

    own_only = _collect_activated_extras_of(fx, "tools", include_project_dependencies = False)
    asserts.equals(env, None, own_only(fx.six_old))
    asserts.equals(env, None, own_only(fx.six_new))
    asserts.equals(env, {"": 1}, own_only(fx.six_default))

    return unittest.end(env)

collect_activated_extras_conflict_project_dependencies_test = unittest.make(
    _collect_activated_extras_conflict_project_dependencies_test_impl,
)

def _collect_activated_extras_normalized_group_name_test_impl(ctx):
    env = unittest.begin(ctx)

    # uv.lock spells groups normalized; a pyproject group `Dev_GPU` is locked
    # as `dev-gpu` and must still find its locked versions.
    project_data = {
        "project": {"name": "test_project"},
        "dependency-groups": {"Dev_GPU": ["six"]},
    }
    lock_data = {
        "package": [
            {
                "name": "test_project",
                "version": "0.0.0",
                "source": {"virtual": "."},
                "dev-dependencies": {
                    "dev-gpu": [
                        {"name": "six", "version": "1.16.0"},
                    ],
                },
            },
        ],
    }
    six_116 = ("lock", "six", "1.16.0", "__base__")
    six_117 = ("lock", "six", "1.17.0", "__base__")
    _cfg_names, activated_extras = collect_activated_extras(
        "//:pyproject.toml",
        "lock",
        project_data,
        lock_data,
        {},
        {six_116: {}, six_117: {}},
        {"six": {"1.16.0": 1, "1.17.0": 1}},
    )

    # The group's locked version wins over the highest one in the lockfile.
    asserts.equals(env, {"": 1}, activated_extras[six_116]["Dev_GPU"][six_116])
    asserts.false(env, six_117 in activated_extras)

    return unittest.end(env)

collect_activated_extras_normalized_group_name_test = unittest.make(
    _collect_activated_extras_normalized_group_name_test_impl,
)

def _collect_activated_extras_conflict_virtual_root_test_impl(ctx):
    env = unittest.begin(ctx)
    fx = _conflict_torch_fixture()

    # Virtual workspace root without `[project]` table; lock package name has
    # already been normalized with `_` by normalize_deps.
    virtual_project = {"dependency-groups": fx.project_data["dependency-groups"]}
    virtual_lock = dict(fx.lock_data)
    virtual_lock["package"] = [dict(fx.lock_data["package"][0], name = "conflict_repro")]

    _cfg_names, activated_extras = collect_activated_extras(
        "//:pyproject.toml",
        "lock",
        virtual_project,
        virtual_lock,
        fx.default_versions,
        fx.graph,
        fx.package_versions,
    )

    def markers(dep, group):
        return activated_extras.get(dep, {}).get(group, {}).get(dep)

    asserts.equals(env, None, markers(fx.torch_cu129, "cpu"))
    asserts.equals(env, {"": 1}, markers(fx.torch_cu129, "cuda"))
    asserts.equals(env, None, markers(fx.torch_darwin, "cuda"))
    asserts.equals(env, None, markers(fx.torch_cpu, "cuda"))

    return unittest.end(env)

collect_activated_extras_conflict_virtual_root_test = unittest.make(
    _collect_activated_extras_conflict_virtual_root_test_impl,
)

def _collect_activated_extras_conflict_no_dep_groups_test_impl(ctx):
    env = unittest.begin(ctx)
    fx = _conflict_torch_fixture()

    # Project without `[dependency-groups]`: the fallback configuration is not
    # a conflict group, so it must drop group-only forks and keep the default
    # `extra != cpu and extra != cuda` branch unconditionally.
    project_without_groups = {"project": {"name": "conflict-repro"}}
    lock_without_groups = dict(fx.lock_data, manifest = {"members": ["lib"]})

    _cfg_names, activated_extras = collect_activated_extras(
        "//:pyproject.toml",
        "lock",
        project_without_groups,
        lock_without_groups,
        fx.default_versions,
        fx.graph,
        fx.package_versions,
    )

    def markers(dep):
        return activated_extras.get(dep, {}).get("conflict-repro", {}).get(dep)

    asserts.equals(env, {"": 1}, markers(fx.torch_darwin))
    asserts.equals(env, None, markers(fx.torch_cpu))
    asserts.equals(env, None, markers(fx.torch_cu129))

    return unittest.end(env)

collect_activated_extras_conflict_no_dep_groups_test = unittest.make(
    _collect_activated_extras_conflict_no_dep_groups_test_impl,
)

def _collect_activated_extras_conflict_normalized_group_name_test_impl(ctx):
    env = unittest.begin(ctx)

    # Group name `Dev_GPU` in pyproject.toml matches `dev-gpu` in uv.lock both
    # for lockfile group preferences (via normalize_name -> `_`) and conflict
    # routing labels (via _uv_normalize -> `-`).
    dev_gpu_label = "group-14-conflict-repro-dev-gpu"
    cpu_label = "group-14-conflict-repro-cpu"
    project_data = {
        "project": {"name": "conflict-repro"},
        "dependency-groups": {
            "Dev_GPU": ["lib"],
            "cpu": ["lib"],
        },
    }
    lock_data = {
        "conflicts": [[
            {"package": "conflict-repro", "group": "dev-gpu"},
            {"package": "conflict-repro", "group": "cpu"},
        ]],
        "package": [
            {
                "name": "conflict_repro",
                "version": "0.0.0",
                "source": {"virtual": "."},
                "dev-dependencies": {
                    "dev-gpu": [{"name": "lib", "version": "0.1.0"}],
                    "cpu": [{"name": "lib", "version": "0.1.0"}],
                },
            },
        ],
    }
    lib = ("lock", "lib", "0.1.0", "__base__")
    torch_gpu = ("lock", "torch", "2.9.1+cu129", "__base__")
    torch_cpu = ("lock", "torch", "2.9.1+cpu", "__base__")
    graph = {
        lib: {
            torch_gpu: {"extra == '{}'".format(dev_gpu_label): 1},
            torch_cpu: {"extra == '{}'".format(cpu_label): 1},
        },
        torch_gpu: {},
        torch_cpu: {},
    }

    _cfg_names, activated_extras = collect_activated_extras(
        "//:pyproject.toml",
        "lock",
        project_data,
        lock_data,
        {"lib": lib},
        graph,
        {"lib": {"0.1.0": 1}, "torch": {"2.9.1+cu129": 1, "2.9.1+cpu": 1}},
    )

    asserts.equals(env, {"": 1}, activated_extras[torch_gpu]["Dev_GPU"][torch_gpu])
    asserts.equals(env, None, activated_extras.get(torch_cpu, {}).get("Dev_GPU"))
    asserts.equals(env, {"": 1}, activated_extras[torch_cpu]["cpu"][torch_cpu])
    asserts.equals(env, None, activated_extras.get(torch_gpu, {}).get("cpu"))

    return unittest.end(env)

collect_activated_extras_conflict_normalized_group_name_test = unittest.make(
    _collect_activated_extras_conflict_normalized_group_name_test_impl,
)

def projectfile_test_suite():
    unittest.suite(
        "extract_requirement_marker_pairs_tests",
        extract_requirement_marker_pairs_multi_version_no_specifier_test,
        extract_requirement_marker_pairs_multi_version_with_specifier_test,
        extract_requirement_marker_pairs_single_version_via_map_test,
        extract_requirement_marker_pairs_with_extras_test,
        extract_requirement_marker_pairs_preferred_overrides_version_map_test,
        extract_requirement_marker_pairs_preferred_overrides_multi_version_test,
        extract_requirement_marker_pairs_preferred_satisfying_wildcard_test,
        extract_requirement_marker_pairs_unsatisfied_preferred_matches_lock_test,
        extract_requirement_marker_pairs_unsatisfied_single_version_falls_back_test,
        collect_activated_extras_transitive_remap_test,
        collect_activated_extras_keeps_project_dependencies_in_groups_test,
        collect_activated_extras_keeps_workspace_members_in_groups_test,
        collect_activated_extras_project_dependencies_hyphenated_conflict_group_test,
        collect_activated_extras_project_dependencies_preserve_markers_test,
        collect_activated_extras_platform_split_transitive_markers_test,
        collect_activated_extras_conditional_cycle_test,
        collect_activated_extras_clause_rendering_collision_test,
        collect_activated_extras_conflict_groups_test,
        collect_activated_extras_conflict_platform_split_test,
        collect_activated_extras_conflict_extra_fork_test,
        collect_activated_extras_conflict_project_extra_test,
        collect_activated_extras_conflict_project_dependencies_test,
        collect_activated_extras_normalized_group_name_test,
        collect_activated_extras_conflict_virtual_root_test,
        collect_activated_extras_conflict_no_dep_groups_test,
        collect_activated_extras_conflict_normalized_group_name_test,
    )
