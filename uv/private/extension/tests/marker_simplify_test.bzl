"""Tests for marker_simplify.bzl."""

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//uv/private/extension:marker_simplify.bzl", "conflict_group_extra", "conflict_group_extras", "simplify_conflict_markers", "simplify_extra_marker")

# Markers as `uv lock` writes them for a project `conflict-repro` whose groups
# `cpu` and `cuda` conflict, each with its own torch index.
_CPU = "group-14-conflict-repro-cpu"
_CUDA = "group-14-conflict-repro-cuda"
_TORCH_DARWIN = "(sys_platform == 'darwin' and extra == '{cpu}') or (extra == '{cpu}' and extra == '{cuda}')".format(cpu = _CPU, cuda = _CUDA)
_TORCH_CPU = "(sys_platform != 'darwin' and extra == '{cpu}') or (extra == '{cpu}' and extra == '{cuda}')".format(cpu = _CPU, cuda = _CUDA)
_TORCH_PYPI = "(extra != '{cpu}' and extra != '{cuda}') or (extra == '{cpu}' and extra == '{cuda}')".format(cpu = _CPU, cuda = _CUDA)
_TORCH_CU129 = "extra == '{cuda}'".format(cuda = _CUDA)
_LABELS = {_CPU: 1, _CUDA: 1}
_CPU_ROUTING = struct(extra = _CPU, labels = _LABELS, active = {_CPU: 1})
_CUDA_ROUTING = struct(extra = _CUDA, labels = _LABELS, active = {_CUDA: 1})
_INACTIVE = struct(extra = "", labels = _LABELS, active = {})

def _active(routing):
    return getattr(routing, "active", None)

def _simplify_extra_marker_test_impl(ctx):
    env = unittest.begin(ctx)

    # Markers without `extra` pass through, re-rendered with normalized quoting.
    asserts.equals(env, "", simplify_extra_marker("", "build"))
    asserts.equals(env, "sys_platform == \"win32\"", simplify_extra_marker("sys_platform == 'win32'", "build"))

    # A matching extra collapses the marker to true ("").
    asserts.equals(env, "", simplify_extra_marker("extra == 'build'", "build"))

    # A non-matching extra collapses to false (None), dropping the edge.
    asserts.equals(env, None, simplify_extra_marker("extra == 'build'", "other"))

    # Mixed markers reduce to their platform residual, or vanish per the extra.
    asserts.equals(env, "sys_platform == \"win32\"", simplify_extra_marker("extra == 'build' and sys_platform == 'win32'", "build"))
    asserts.equals(env, None, simplify_extra_marker("extra == 'build' and sys_platform == 'win32'", "other"))
    asserts.equals(env, "", simplify_extra_marker("extra == 'build' or sys_platform == 'win32'", "build"))
    asserts.equals(env, "sys_platform == \"win32\"", simplify_extra_marker("extra == 'build' or sys_platform == 'win32'", "other"))

    return unittest.end(env)

simplify_extra_marker_test = unittest.make(
    _simplify_extra_marker_test_impl,
)

def _conflict_group_extra_test_impl(ctx):
    env = unittest.begin(ctx)

    asserts.equals(env, _CPU, conflict_group_extra("conflict-repro", "cpu"))

    # Both names are normalized the way uv normalizes them before counting.
    asserts.equals(env, "group-10-my-project-dev-gpu", conflict_group_extra("My_Project", "Dev.GPU"))
    asserts.equals(env, _CUDA, conflict_group_extra("conflict__repro", "CUDA"))

    project_data = {
        "project": {"name": "conflict-repro"},
        "dependency-groups": {"cpu": ["torch"], "cuda": ["torch"]},
    }
    conflicts = [[
        {"package": "conflict-repro", "group": "cpu"},
        {"package": "conflict-repro", "group": "cuda"},
    ]]
    asserts.equals(
        env,
        {"cpu": _CPU_ROUTING, "cuda": _CUDA_ROUTING},
        conflict_group_extras(project_data, {"conflicts": conflicts}),
    )

    # Without conflicts uv writes no routing markers, so there is nothing to decide.
    asserts.equals(env, {}, conflict_group_extras(project_data, {}))

    # Virtual workspace root without [project].name resolves the root name from
    # the virtual="." lockfile package (including after normalize_deps turns
    # hyphens into underscores).
    virtual_project = {"dependency-groups": {"cpu": ["torch"], "cuda": ["torch"]}}
    virtual_lock = {
        "conflicts": conflicts,
        "package": [{"name": "conflict_repro", "source": {"virtual": "."}}],
    }
    asserts.equals(
        env,
        {"cpu": _CPU_ROUTING, "cuda": _CUDA_ROUTING},
        conflict_group_extras(virtual_project, virtual_lock),
    )

    # Configurations absent from [dependency-groups] (such as `default` or the
    # fallback project configuration when [dependency-groups] is omitted) get
    # an empty active extra so conflict-routing markers still simplify.
    asserts.equals(
        env,
        {"cpu": _CPU_ROUTING, "cuda": _CUDA_ROUTING, "default": _INACTIVE},
        conflict_group_extras(project_data, {"conflicts": conflicts}, ["default", "cpu", "cuda"]),
    )
    asserts.equals(
        env,
        {"conflict-repro": _INACTIVE},
        conflict_group_extras({"project": {"name": "conflict-repro"}}, {"conflicts": conflicts}),
    )

    return unittest.end(env)

conflict_group_extra_test = unittest.make(
    _conflict_group_extra_test_impl,
)

def _conflict_group_extras_active_labels_test_impl(ctx):
    """A configuration activates its group's label and those of the extras its requirements ask for."""
    env = unittest.begin(ctx)

    project_data = {
        "project": {
            "name": "My_Project",
            "dependencies": ["my-project[base]"],
            "optional-dependencies": {"base": ["lib"], "gpu": ["lib"]},
        },
        "dependency-groups": {
            "tools": [{"include-group": "lint"}, "my_project[gpu, absent]"],
            "lint": ["lib"],
        },
    }
    lock_data = {
        "conflicts": [[
            {"package": "my-project", "extra": "base"},
            {"package": "my-project", "extra": "gpu"},
        ]],
    }
    tools = "group-10-my-project-tools"
    lint = "group-10-my-project-lint"
    base = "extra-10-my-project-base"
    gpu = "extra-10-my-project-gpu"

    with_default = conflict_group_extras(project_data, lock_data)
    asserts.equals(env, {tools: 1, base: 1, gpu: 1}, _active(with_default["tools"]))
    asserts.equals(env, {lint: 1, base: 1}, _active(with_default["lint"]))

    # A configuration that is no dependency group is the project itself: it
    # turns on what `project.dependencies` asks for.
    project = conflict_group_extras(project_data, lock_data, ["default"])["default"]
    asserts.equals(env, {base: 1}, _active(project))

    return unittest.end(env)

conflict_group_extras_active_labels_test = unittest.make(
    _conflict_group_extras_active_labels_test_impl,
)

def _conflict_group_extras_project_extra_test_impl(ctx):
    """A project without dependency groups turns on the extras its main dependencies ask for."""
    env = unittest.begin(ctx)

    project_data = {
        "project": {
            "name": "proj",
            "dependencies": ["lib", "proj[cu124]"],
            "optional-dependencies": {"cpu": ["lib"], "cu124": ["lib"]},
        },
    }
    lock_data = {
        "conflicts": [[
            {"package": "proj", "extra": "cpu"},
            {"package": "proj", "extra": "cu124"},
        ]],
    }
    project = conflict_group_extras(project_data, lock_data)["proj"]
    cu124_label = "extra-4-proj-cu124"
    cu124_edge = "extra == '{}'".format(cu124_label)
    default_edge = "extra != 'extra-4-proj-cpu' and extra != '{}'".format(cu124_label)

    asserts.equals(env, {cu124_label: 1}, _active(project))
    asserts.equals(env, {"": 1}, simplify_conflict_markers({cu124_edge: 1}, project))
    asserts.equals(env, {}, simplify_conflict_markers({default_edge: 1}, project))

    return unittest.end(env)

conflict_group_extras_project_extra_test = unittest.make(
    _conflict_group_extras_project_extra_test_impl,
)

def _simplify_conflict_markers_test_impl(ctx):
    env = unittest.begin(ctx)

    # The cpu group keeps its two CPU-index wheels, split by platform alone
    # (the evaluator keeps the residual term's own parentheses).
    asserts.equals(env, {"(sys_platform == \"darwin\")": 1}, simplify_conflict_markers({_TORCH_DARWIN: 1}, _CPU_ROUTING))
    asserts.equals(env, {"(sys_platform != \"darwin\")": 1}, simplify_conflict_markers({_TORCH_CPU: 1}, _CPU_ROUTING))
    asserts.equals(env, {}, simplify_conflict_markers({_TORCH_CU129: 1}, _CPU_ROUTING))
    asserts.equals(env, {}, simplify_conflict_markers({_TORCH_PYPI: 1}, _CPU_ROUTING))

    # The cuda group keeps only the cu129 wheel, unconditionally.
    asserts.equals(env, {}, simplify_conflict_markers({_TORCH_DARWIN: 1}, _CUDA_ROUTING))
    asserts.equals(env, {}, simplify_conflict_markers({_TORCH_CPU: 1}, _CUDA_ROUTING))
    asserts.equals(env, {"": 1}, simplify_conflict_markers({_TORCH_CU129: 1}, _CUDA_ROUTING))
    asserts.equals(env, {}, simplify_conflict_markers({_TORCH_PYPI: 1}, _CUDA_ROUTING))

    # A group outside every conflict set: `extra != ...` holds for the others.
    other = struct(extra = "group-14-conflict-repro-docs", labels = _LABELS, active = {"group-14-conflict-repro-docs": 1})
    asserts.equals(env, {"": 1}, simplify_conflict_markers({_TORCH_PYPI: 1}, other))
    asserts.equals(env, {}, simplify_conflict_markers({_TORCH_CU129: 1}, other))

    # A configuration with no active dependency group (e.g. `default` or a
    # project without `[dependency-groups]`): `extra == ""` keeps only the
    # non-conflicting fallback branch.
    asserts.equals(env, {"": 1}, simplify_conflict_markers({_TORCH_PYPI: 1}, _INACTIVE))
    asserts.equals(env, {}, simplify_conflict_markers({_TORCH_DARWIN: 1}, _INACTIVE))
    asserts.equals(env, {}, simplify_conflict_markers({_TORCH_CPU: 1}, _INACTIVE))
    asserts.equals(env, {}, simplify_conflict_markers({_TORCH_CU129: 1}, _INACTIVE))

    # A marker that also names a package extra is not the group's to decide.
    mixed = "extra == 'cuda' and extra == '{}'".format(_CUDA)
    asserts.equals(env, {mixed: 1}, simplify_conflict_markers({mixed: 1}, _CPU_ROUTING))

    # Markers without conflict terms, and locks without conflicts, are untouched.
    asserts.equals(env, {"sys_platform == 'linux'": 1}, simplify_conflict_markers({"sys_platform == 'linux'": 1}, _CPU_ROUTING))
    asserts.equals(env, {"": 1}, simplify_conflict_markers({"": 1}, _CPU_ROUTING))
    asserts.equals(env, {_TORCH_CPU: 1}, simplify_conflict_markers({_TORCH_CPU: 1}, None))

    return unittest.end(env)

simplify_conflict_markers_test = unittest.make(
    _simplify_conflict_markers_test_impl,
)

def _simplify_conflict_markers_decides_extra_labels_test_impl(ctx):
    """A three-way fork between two optional extras and the default follows the extras a group turns on."""
    env = unittest.begin(ctx)

    project_data = {
        "project": {
            "name": "proj",
            "optional-dependencies": {"cpu": ["lib"], "cu124": ["lib"]},
        },
        "dependency-groups": {"dev": ["proj[cu124]"], "docs": ["lib"]},
    }
    lock_data = {
        "conflicts": [[
            {"package": "proj", "extra": "cpu"},
            {"package": "proj", "extra": "cu124"},
        ]],
    }
    routing = conflict_group_extras(project_data, lock_data)
    dev = routing["dev"]
    docs = routing["docs"]
    cu124_label = "extra-4-proj-cu124"
    cu124_edge = "extra == '{}'".format(cu124_label)
    default_edge = "extra == 'extra-4-proj-cpu' or extra != '{}'".format(cu124_label)

    asserts.equals(env, {"group-4-proj-dev": 1, cu124_label: 1}, _active(dev))
    asserts.equals(env, {"group-4-proj-docs": 1}, _active(docs))

    asserts.equals(env, {"": 1}, simplify_conflict_markers({cu124_edge: 1}, dev))
    asserts.equals(env, {}, simplify_conflict_markers({default_edge: 1}, dev))

    asserts.equals(env, {}, simplify_conflict_markers({cu124_edge: 1}, docs))
    asserts.equals(env, {"": 1}, simplify_conflict_markers({default_edge: 1}, docs))

    # A package extra is no routing label: a group that turns it on still leaves it alone.
    package_extra = "extra == 'cu124'"
    asserts.equals(env, {package_extra: 1}, simplify_conflict_markers({package_extra: 1}, dev))

    # Environment terms survive next to the decided label.
    platform_edge = "(sys_platform == 'darwin' and extra == '{}') or (extra != '{}')".format(cu124_label, cu124_label)
    asserts.equals(env, {'(sys_platform == "darwin")': 1}, simplify_conflict_markers({platform_edge: 1}, dev))
    asserts.equals(env, {"": 1}, simplify_conflict_markers({platform_edge: 1}, docs))

    return unittest.end(env)

simplify_conflict_markers_decides_extra_labels_test = unittest.make(
    _simplify_conflict_markers_decides_extra_labels_test_impl,
)

def marker_simplify_test_suite():
    unittest.suite(
        "marker_simplify_tests",
        simplify_extra_marker_test,
        conflict_group_extra_test,
        conflict_group_extras_active_labels_test,
        conflict_group_extras_project_extra_test,
        simplify_conflict_markers_test,
        simplify_conflict_markers_decides_extra_labels_test,
    )
