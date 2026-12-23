load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//uv/private/extension:lockfile.bzl", "build_marker_graph", "normalize_deps")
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

def _collect_activated_extras_resolution_markers_project_deps_with_groups_test_impl(ctx):
    """Project dependencies forked by resolution-markers fan out inside explicit dependency groups."""
    env = unittest.begin(ctx)
    darwin = "sys_platform != 'linux'"
    linux = "sys_platform == 'linux'"
    project_data = {
        "project": {
            "name": "backend",
            "dependencies": [
                "torch==2.9.1",
                "torchvision",
            ],
        },
        "dependency-groups": {
            "dev": ["pytest"],
        },
    }
    lock_data = {
        "resolution-markers": [darwin, linux],
        "package": [
            {
                "name": "backend",
                "version": "1.0.0",
                "source": {"virtual": "."},
                "dependencies": [
                    {"name": "torch", "version": "2.9.1", "marker": darwin},
                    {"name": "torch", "version": "2.9.1+cu130", "marker": linux},
                    {"name": "torchvision", "version": "0.24.1", "marker": darwin},
                    {"name": "torchvision", "version": "0.24.1+cu130", "marker": linux},
                ],
                "dev-dependencies": {
                    "dev": [{"name": "pytest"}],
                },
            },
            {
                "name": "torch",
                "version": "2.9.1",
                "resolution-markers": [darwin],
            },
            {
                "name": "torch",
                "version": "2.9.1+cu130",
                "resolution-markers": [linux],
                "dependencies": [{"name": "nvidia-cublas"}],
            },
            {
                "name": "nvidia-cublas",
                "version": "13.0.0.19",
            },
            {
                "name": "torchvision",
                "version": "0.24.1",
                "resolution-markers": [darwin],
                "dependencies": [{"name": "torch", "version": "2.9.1", "marker": darwin}],
            },
            {
                "name": "torchvision",
                "version": "0.24.1+cu130",
                "resolution-markers": [linux],
                "dependencies": [{"name": "torch", "version": "2.9.1+cu130", "marker": linux}],
            },
            {
                "name": "pytest",
                "version": "8.3.0",
            },
        ],
    }
    torch_darwin = ("lock", "torch", "2.9.1", "__base__")
    torch_cuda = ("lock", "torch", "2.9.1+cu130", "__base__")
    cublas = ("lock", "nvidia_cublas", "13.0.0.19", "__base__")
    tv_darwin = ("lock", "torchvision", "0.24.1", "__base__")
    tv_cuda = ("lock", "torchvision", "0.24.1+cu130", "__base__")
    pytest_dep = ("lock", "pytest", "8.3.0", "__base__")
    graph = {
        torch_darwin: {},
        torch_cuda: {cublas: {"": 1}},
        cublas: {},
        tv_darwin: {torch_darwin: {darwin: 1}},
        tv_cuda: {torch_cuda: {linux: 1}},
        pytest_dep: {},
    }
    default_versions = {
        "nvidia_cublas": cublas,
        "pytest": pytest_dep,
    }
    package_versions = {
        "torch": {"2.9.1": 1, "2.9.1+cu130": 1},
        "torchvision": {"0.24.1": 1, "0.24.1+cu130": 1},
        "nvidia_cublas": {"13.0.0.19": 1},
        "pytest": {"8.3.0": 1},
    }

    _cfgs, activated_extras = collect_activated_extras(
        "//:pyproject.toml",
        "lock",
        project_data,
        lock_data,
        default_versions,
        graph,
        package_versions,
    )

    asserts.equals(env, {darwin: 1}, activated_extras.get(torch_darwin, {}).get("dev", {}).get(torch_darwin, {}))
    asserts.equals(env, {linux: 1}, activated_extras.get(torch_cuda, {}).get("dev", {}).get(torch_cuda, {}))
    asserts.equals(env, {darwin: 1}, activated_extras.get(tv_darwin, {}).get("dev", {}).get(tv_darwin, {}))
    asserts.equals(env, {linux: 1}, activated_extras.get(tv_cuda, {}).get("dev", {}).get(tv_cuda, {}))
    asserts.equals(env, {linux: 1}, activated_extras.get(cublas, {}).get("dev", {}).get(cublas, {}))
    asserts.equals(env, {"": 1}, activated_extras.get(pytest_dep, {}).get("dev", {}).get(pytest_dep, {}))
    return unittest.end(env)

collect_activated_extras_resolution_markers_project_deps_with_groups_test = unittest.make(
    _collect_activated_extras_resolution_markers_project_deps_with_groups_test_impl,
)

def _collect_activated_extras_resolution_markers_dev_group_fork_test_impl(ctx):
    """A dependency group with platform-forked versions activates every locked fork with its marker."""
    env = unittest.begin(ctx)
    darwin = "sys_platform == 'darwin'"
    linux = "sys_platform == 'linux'"
    project_data = {
        "project": {"name": "app"},
        "dependency-groups": {
            "ml": ["torch==2.5.1"],
        },
    }
    lock_data = {
        "resolution-markers": [darwin, linux],
        "package": [
            {
                "name": "app",
                "version": "1.0.0",
                "source": {"virtual": "."},
                "dev-dependencies": {
                    "ml": [
                        {"name": "torch", "version": "2.5.1", "marker": darwin},
                        {"name": "torch", "version": "2.5.1+cpu", "marker": linux},
                    ],
                },
            },
            {
                "name": "torch",
                "version": "2.5.1",
                "resolution-markers": [darwin],
            },
            {
                "name": "torch",
                "version": "2.5.1+cpu",
                "resolution-markers": [linux],
            },
        ],
    }
    torch_darwin = ("lock", "torch", "2.5.1", "__base__")
    torch_cpu = ("lock", "torch", "2.5.1+cpu", "__base__")
    graph = {
        torch_darwin: {},
        torch_cpu: {},
    }
    package_versions = {
        "torch": {"2.5.1": 1, "2.5.1+cpu": 1},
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

    asserts.equals(env, {darwin: 1}, activated_extras.get(torch_darwin, {}).get("ml", {}).get(torch_darwin, {}))
    asserts.equals(env, {linux: 1}, activated_extras.get(torch_cpu, {}).get("ml", {}).get(torch_cpu, {}))
    return unittest.end(env)

collect_activated_extras_resolution_markers_dev_group_fork_test = unittest.make(
    _collect_activated_extras_resolution_markers_dev_group_fork_test_impl,
)

def _collect_activated_extras_resolution_markers_without_edge_markers_test_impl(ctx):
    """Per-package resolution-markers gate locked forks even when dependency edges omit markers."""
    env = unittest.begin(ctx)
    darwin = "sys_platform == 'darwin'"
    linux = "sys_platform == 'linux'"
    project_data = {
        "project": {
            "name": "backend",
            "dependencies": ["torch==2.9.1"],
        },
        "dependency-groups": {
            "dev": ["pytest"],
        },
    }
    lock_data = {
        "resolution-markers": [darwin, linux],
        "package": [
            {
                "name": "backend",
                "version": "1.0.0",
                "source": {"virtual": "."},
                "dependencies": [
                    {"name": "torch", "version": "2.9.1"},
                    {"name": "torch", "version": "2.9.1+cu130"},
                ],
                "dev-dependencies": {
                    "dev": [{"name": "pytest"}],
                },
            },
            {
                "name": "torch",
                "version": "2.9.1",
                "resolution-markers": [darwin],
            },
            {
                "name": "torch",
                "version": "2.9.1+cu130",
                "resolution-markers": [linux],
                "dependencies": [{"name": "nvidia-cublas"}],
            },
            {
                "name": "nvidia-cublas",
                "version": "13.0.0.19",
            },
            {
                "name": "pytest",
                "version": "8.3.0",
            },
        ],
    }
    default_versions, package_versions, normalized_lock = normalize_deps("lock", lock_data)
    graph = build_marker_graph("lock", normalized_lock)
    torch_darwin = ("lock", "torch", "2.9.1", "__base__")
    torch_cuda = ("lock", "torch", "2.9.1+cu130", "__base__")
    cublas = ("lock", "nvidia_cublas", "13.0.0.19", "__base__")

    _cfgs, activated_extras = collect_activated_extras(
        "//:pyproject.toml",
        "lock",
        project_data,
        normalized_lock,
        default_versions,
        graph,
        package_versions,
    )
    asserts.equals(env, {darwin: 1}, activated_extras.get(torch_darwin, {}).get("dev", {}).get(torch_darwin, {}))
    asserts.equals(env, {linux: 1}, activated_extras.get(torch_cuda, {}).get("dev", {}).get(torch_cuda, {}))
    asserts.equals(env, {linux: 1}, activated_extras.get(cublas, {}).get("dev", {}).get(cublas, {}))

    no_groups_project = {
        "project": {
            "name": "backend",
            "dependencies": ["torch==2.9.1"],
        },
    }
    _cfgs2, activated_no_groups = collect_activated_extras(
        "//:pyproject.toml",
        "lock",
        no_groups_project,
        normalized_lock,
        default_versions,
        graph,
        package_versions,
    )
    asserts.equals(env, {darwin: 1}, activated_no_groups.get(torch_darwin, {}).get("backend", {}).get(torch_darwin, {}))
    asserts.equals(env, {linux: 1}, activated_no_groups.get(torch_cuda, {}).get("backend", {}).get(torch_cuda, {}))
    asserts.equals(env, {linux: 1}, activated_no_groups.get(cublas, {}).get("backend", {}).get(cublas, {}))
    return unittest.end(env)

collect_activated_extras_resolution_markers_without_edge_markers_test = unittest.make(
    _collect_activated_extras_resolution_markers_without_edge_markers_test_impl,
)

def _collect_activated_extras_single_marker_gated_candidate_fallback_test_impl(ctx):
    """A marker-gated direct dependency does not overwrite a transitive version for other platforms."""
    env = unittest.begin(ctx)
    linux = "sys_platform == 'linux'"
    not_linux = "sys_platform != 'linux'"
    project_data = {
        "project": {"name": "test_project"},
        "dependency-groups": {
            "group_f": ["retrying", "six"],
        },
    }
    lock_data = {
        "package": [
            {
                "name": "test_project",
                "version": "0.0.0",
                "source": {"virtual": "."},
                "dev-dependencies": {
                    "group_f": [
                        {"name": "retrying"},
                        {"name": "six", "version": "1.16.0", "marker": linux},
                    ],
                },
            },
        ],
    }
    six_116 = ("lock", "six", "1.16.0", "__base__")
    six_117 = ("lock", "six", "1.17.0", "__base__")
    retrying = ("lock", "retrying", "1.3.4", "__base__")
    graph = {
        retrying: {six_117: {not_linux: 1}},
        six_116: {},
        six_117: {},
    }
    default_versions = {"retrying": retrying}
    package_versions = {
        "retrying": {"1.3.4": 1},
        "six": {"1.16.0": 1, "1.17.0": 1},
    }

    _cfgs, activated_extras = collect_activated_extras(
        "//:pyproject.toml",
        "lock",
        project_data,
        lock_data,
        default_versions,
        graph,
        package_versions,
    )

    asserts.equals(env, {linux: 1}, activated_extras.get(six_116, {}).get("group_f", {}).get(six_116, {}))
    asserts.equals(env, {not_linux: 1}, activated_extras.get(six_117, {}).get("group_f", {}).get(six_117, {}))
    return unittest.end(env)

collect_activated_extras_single_marker_gated_candidate_fallback_test = unittest.make(
    _collect_activated_extras_single_marker_gated_candidate_fallback_test_impl,
)

def _collect_activated_extras_unforked_quote_normalized_marker_test_impl(ctx):
    """Unforked locks keep the exact requirement marker when uv normalizes quotes."""
    env = unittest.begin(ctx)
    req_marker = 'sys_platform != "win32"'
    lock_marker = "sys_platform != 'win32'"
    project_data = {
        "project": {"name": "app"},
        "dependency-groups": {
            "dev": ["pytest; {}".format(req_marker), "six==1.16.0; {}".format(req_marker)],
        },
    }
    lock_data = {
        "package": [
            {
                "name": "app",
                "version": "1.0.0",
                "source": {"virtual": "."},
                "dev-dependencies": {
                    "dev": [
                        {"name": "pytest", "marker": lock_marker},
                        {"name": "six", "version": "1.16.0", "marker": lock_marker},
                    ],
                },
            },
            {"name": "pytest", "version": "8.3.0"},
            {"name": "six", "version": "1.16.0"},
            {"name": "six", "version": "1.17.0"},
        ],
    }
    pytest_dep = ("lock", "pytest", "8.3.0", "__base__")
    six_116 = ("lock", "six", "1.16.0", "__base__")
    graph = {pytest_dep: {}, six_116: {}}
    default_versions = {"pytest": pytest_dep}
    package_versions = {"pytest": {"8.3.0": 1}, "six": {"1.16.0": 1, "1.17.0": 1}}

    _cfgs, activated_extras = collect_activated_extras(
        "//:pyproject.toml",
        "lock",
        project_data,
        lock_data,
        default_versions,
        graph,
        package_versions,
    )

    asserts.equals(env, {req_marker: 1}, activated_extras.get(pytest_dep, {}).get("dev", {}).get(pytest_dep, {}))
    asserts.equals(env, {req_marker: 1}, activated_extras.get(six_116, {}).get("dev", {}).get(six_116, {}))
    return unittest.end(env)

collect_activated_extras_unforked_quote_normalized_marker_test = unittest.make(
    _collect_activated_extras_unforked_quote_normalized_marker_test_impl,
)

def _collect_activated_extras_editable_sibling_ignored_test_impl(ctx):
    """Editable sibling workspace members do not override the active project's group preferences."""
    env = unittest.begin(ctx)
    project_data = {
        "project": {"name": "app"},
        "dependency-groups": {
            "dev": ["packaging"],
        },
    }
    lock_data = {
        "package": [
            {
                "name": "app",
                "version": "1.0.0",
                "source": {"virtual": "."},
                "dev-dependencies": {
                    "dev": [{"name": "packaging", "version": "24.0"}],
                },
            },
            {
                "name": "other_member",
                "version": "1.0.0",
                "source": {"editable": "other"},
                "dev-dependencies": {
                    "dev": [{"name": "packaging", "version": "21.3"}],
                },
            },
        ],
    }
    pkg_21 = ("lock", "packaging", "21.3", "__base__")
    pkg_24 = ("lock", "packaging", "24.0", "__base__")
    graph = {pkg_21: {}, pkg_24: {}}
    package_versions = {"packaging": {"21.3": 1, "24.0": 1}}

    _cfgs, activated_extras = collect_activated_extras(
        "//:pyproject.toml",
        "lock",
        project_data,
        lock_data,
        {},
        graph,
        package_versions,
    )

    asserts.equals(env, {"": 1}, activated_extras.get(pkg_24, {}).get("dev", {}).get(pkg_24, {}))
    asserts.false(env, "dev" in activated_extras.get(pkg_21, {}))
    return unittest.end(env)

collect_activated_extras_editable_sibling_ignored_test = unittest.make(
    _collect_activated_extras_editable_sibling_ignored_test_impl,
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

def _collect_activated_extras_conflict_single_marker_candidate_not_preferred_test_impl(ctx):
    """A single surviving candidate that still carries an environment marker must not become a group preference."""
    env = unittest.begin(ctx)
    linux = "sys_platform == 'linux'"
    not_linux = "sys_platform != 'linux'"
    project_data = {
        "project": {"name": "conflict-repro"},
        "dependency-groups": {
            "cpu": ["lib"],
            "cuda": ["lib"],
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
                        {"name": "six", "version": "1.16.0", "marker": "sys_platform == 'linux' and extra == '{}'".format(_CPU)},
                        {"name": "six", "version": "1.17.0", "marker": "extra == '{}'".format(_CUDA)},
                    ],
                    "cuda": [
                        {"name": "lib", "version": "0.1.0"},
                        {"name": "six", "version": "1.17.0", "marker": "extra == '{}'".format(_CUDA)},
                    ],
                },
            },
        ],
    }
    lib = ("lock", "lib", "0.1.0", "__base__")
    six_116 = ("lock", "six", "1.16.0", "__base__")
    six_117 = ("lock", "six", "1.17.0", "__base__")
    graph = {
        lib: {
            six_116: {linux: 1},
            six_117: {not_linux: 1},
        },
        six_116: {},
        six_117: {},
    }

    _cfg_names, activated_extras = collect_activated_extras(
        "//:pyproject.toml",
        "lock",
        project_data,
        lock_data,
        {"lib": lib},
        graph,
        {"lib": {"0.1.0": 1}, "six": {"1.16.0": 1, "1.17.0": 1}},
    )

    asserts.equals(env, {linux: 1}, activated_extras.get(six_116, {}).get("cpu", {}).get(six_116, {}))
    asserts.equals(env, {not_linux: 1}, activated_extras.get(six_117, {}).get("cpu", {}).get(six_117, {}))
    asserts.equals(env, {linux: 1, not_linux: 1}, activated_extras.get(six_117, {}).get("cuda", {}).get(six_117, {}))
    asserts.equals(env, None, activated_extras.get(six_116, {}).get("cuda"))

    return unittest.end(env)

collect_activated_extras_conflict_single_marker_candidate_not_preferred_test = unittest.make(
    _collect_activated_extras_conflict_single_marker_candidate_not_preferred_test_impl,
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
        collect_activated_extras_project_dependencies_hyphenated_conflict_group_test,
        collect_activated_extras_project_dependencies_preserve_markers_test,
        collect_activated_extras_platform_split_transitive_markers_test,
        collect_activated_extras_conditional_cycle_test,
        collect_activated_extras_clause_rendering_collision_test,
        collect_activated_extras_resolution_markers_project_deps_with_groups_test,
        collect_activated_extras_resolution_markers_dev_group_fork_test,
        collect_activated_extras_resolution_markers_without_edge_markers_test,
        collect_activated_extras_single_marker_gated_candidate_fallback_test,
        collect_activated_extras_unforked_quote_normalized_marker_test,
        collect_activated_extras_editable_sibling_ignored_test,
        collect_activated_extras_conflict_groups_test,
        collect_activated_extras_conflict_platform_split_test,
        collect_activated_extras_conflict_extra_fork_test,
        collect_activated_extras_conflict_project_extra_test,
        collect_activated_extras_conflict_project_dependencies_test,
        collect_activated_extras_normalized_group_name_test,
        collect_activated_extras_conflict_virtual_root_test,
        collect_activated_extras_conflict_no_dep_groups_test,
        collect_activated_extras_conflict_normalized_group_name_test,
        collect_activated_extras_conflict_single_marker_candidate_not_preferred_test,
    )
