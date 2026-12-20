"""Unit tests for helpers in defs.bzl"""

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//uv/private:normalize_name.bzl", "normalize_name")
load("//uv/private/extension:defs.bzl", "dedupe_shared_installs", "map_scc_installs", "parse_declared_console_script", "select_sdist", "shared_bdist_exclusions", "shared_install_key")
load("//uv/private/extension:graph_utils.bzl", "collect_build_deps")
load("//uv/private/extension:lockfile.bzl", "DYNAMIC_VERSION", "build_marker_graph", "normalize_deps", "url_basename")
load("//uv/private/markers:pep508_evaluate.bzl", "evaluate")

def _url_basename_test_impl(ctx):
    env = unittest.begin(ctx)

    # A plain registry wheel URL
    asserts.equals(
        env,
        "markupsafe-3.0.3-cp311-cp311-win_amd64.whl",
        url_basename("https://files.pythonhosted.org/packages/83/8a/4414c03d3f891739326e1783338e48fb49781cc915b2e0ee052aa490d586/markupsafe-3.0.3-cp311-cp311-win_amd64.whl"),
    )

    # An sdist URL
    asserts.equals(
        env,
        "foo-1.0.0.tar.gz",
        url_basename("https://files.pythonhosted.org/packages/ab/cd/foo-1.0.0.tar.gz"),
    )

    # A signed/expiring download link (query string is not part of the name)
    asserts.equals(
        env,
        "foo-1.0.0-py3-none-any.whl",
        url_basename("https://mirror.example.com/foo-1.0.0-py3-none-any.whl?Expires=1700000000&Signature=abc%2Fdef"),
    )

    # A PEP 503 hash fragment (fragment is not part of the name)
    asserts.equals(
        env,
        "foo-1.0.0-py3-none-any.whl",
        url_basename("https://pypi.example.com/simple/foo/foo-1.0.0-py3-none-any.whl#sha256=0123456789abcdef"),
    )

    # Both a query string and a fragment
    asserts.equals(
        env,
        "foo-1.0.0-py3-none-any.whl",
        url_basename("https://mirror.example.com/foo-1.0.0-py3-none-any.whl?token=xyz#sha256=0123456789abcdef"),
    )

    # No directory components after the host
    asserts.equals(
        env,
        "foo-1.0.0-py3-none-any.whl",
        url_basename("https://example.com/foo-1.0.0-py3-none-any.whl"),
    )

    return unittest.end(env)

url_basename_test = unittest.make(_url_basename_test_impl)

def _dynamic_version_test_impl(ctx):
    env = unittest.begin(ctx)

    # uv.lock records of source trees with `dynamic = ["version"]` have no `version`.
    lock = {"package": [
        {"name": "app", "source": {"editable": "."}, "dependencies": [{"name": "lib"}]},
        {"name": "lib", "source": {"editable": "lib"}, "dependencies": [{"name": "six"}]},
        {"name": "six", "version": "1.17.0", "source": {"registry": "https://pypi.org/simple"}},
    ]}

    default_versions, package_versions, lock = normalize_deps("lock", lock)
    asserts.equals(env, ("lock", "lib", DYNAMIC_VERSION, "__base__"), default_versions["lib"])
    asserts.equals(env, {DYNAMIC_VERSION: 1}, package_versions["app"])
    asserts.equals(env, DYNAMIC_VERSION, lock["package"][0]["dependencies"][0]["version"])

    graph = build_marker_graph("lock", lock)
    asserts.equals(env, {
        ("lock", "app", DYNAMIC_VERSION, "__base__"): {("lock", "lib", DYNAMIC_VERSION, "__base__"): {"": 1}},
        ("lock", "lib", DYNAMIC_VERSION, "__base__"): {("lock", "six", "1.17.0", "__base__"): {"": 1}},
        ("lock", "six", "1.17.0", "__base__"): {},
    }, graph)

    return unittest.end(env)

dynamic_version_test = unittest.make(_dynamic_version_test_impl)

def _declared_console_script_test_impl(ctx):
    env = unittest.begin(ctx)

    asserts.equals(
        env,
        "tool=package.cli:commands.main",
        parse_declared_console_script("tool", "package.cli:commands.main"),
    )
    asserts.equals(
        env,
        None,
        parse_declared_console_script("tool=other", "package.cli:main"),
        "an equals sign in the script name must not change the encoded assignment",
    )

    return unittest.end(env)

declared_console_script_test = unittest.make(_declared_console_script_test_impl)

def _install_cfg(
        whls,
        exclude_glob = [],
        sbuild = None,
        post_install_patches = [],
        extra_deps = [],
        extra_data = [],
        testonly = False):
    return struct(
        whls = whls,
        exclude_glob = exclude_glob,
        sbuild = sbuild,
        post_install_patches = post_install_patches,
        extra_deps = extra_deps,
        extra_data = extra_data,
        testonly = testonly,
    )

def _shared_install_key_test_impl(ctx):
    env = unittest.begin(ctx)

    ordered = {
        "demo-1.0-cp311-cp311-manylinux.whl": "@whl__demo__aaa//:whl",
        "demo-1.0-py3-none-any.whl": "@whl__demo__bbb//:whl",
    }
    reversed_order = {
        "demo-1.0-py3-none-any.whl": "@whl__demo__bbb//:whl",
        "demo-1.0-cp311-cp311-manylinux.whl": "@whl__demo__aaa//:whl",
    }

    key = shared_install_key(_install_cfg(ordered))

    # Same content across lock universes collapses to one repo.
    asserts.equals(env, key, shared_install_key(_install_cfg(ordered)))

    # Wheel order is significant; reversed candidates are not interchangeable.
    asserts.equals(env, False, key == shared_install_key(_install_cfg(reversed_order)))

    # exclude_glob changes the generated install and must split the identity.
    asserts.equals(
        env,
        False,
        key == shared_install_key(_install_cfg(ordered, exclude_glob = ["**/*.pyi"])),
    )

    # Test-only installs must never be shared with unrestricted installs.
    asserts.equals(env, False, key == shared_install_key(_install_cfg(ordered, testonly = True)))

    # Project-local inputs are never shareable.
    asserts.equals(env, None, shared_install_key(_install_cfg(ordered, sbuild = "@sdist_build__x//:whl")))
    asserts.equals(env, None, shared_install_key(_install_cfg(ordered, post_install_patches = ["//:demo.patch"])))
    asserts.equals(env, None, shared_install_key(_install_cfg(ordered, extra_deps = ["//:extra"])))
    asserts.equals(env, None, shared_install_key(_install_cfg(ordered, extra_data = ["//:data.txt"])))

    return unittest.end(env)

shared_install_key_test = unittest.make(_shared_install_key_test_impl)

def _dedupe_shared_installs_test_impl(ctx):
    env = unittest.begin(ctx)

    cowsay = {"cowsay-6.1-py3-none-any.whl": "@whl__cowsay__x//:whl"}
    numpy = {"numpy-2.0-cp311-cp311-manylinux.whl": "@whl__numpy__y//:whl"}
    install_cfgs = {
        # First lock universe: canonical for cowsay.
        "whl_install__alpha__cowsay__6_1": _install_cfg(cowsay),
        # Second lock universe: identical cowsay collapses onto alpha.
        "whl_install__beta__cowsay__6_1": _install_cfg(cowsay),
        # Distinct package survives untouched.
        "whl_install__beta__numpy__2_0": _install_cfg(numpy),
        # Source-built install is never shareable, even with matching wheels.
        "whl_install__gamma__cowsay__6_1": _install_cfg(cowsay, sbuild = "@sdist_build__gamma//:whl"),
    }

    remap = dedupe_shared_installs(install_cfgs)

    # Only the duplicate shareable install is remapped, onto the first seen.
    asserts.equals(env, {"whl_install__beta__cowsay__6_1": "whl_install__alpha__cowsay__6_1"}, remap)

    # The dropped repo is gone; canonical, distinct, and project-local stay.
    asserts.equals(
        env,
        ["whl_install__alpha__cowsay__6_1", "whl_install__beta__numpy__2_0", "whl_install__gamma__cowsay__6_1"],
        sorted(install_cfgs.keys()),
    )

    return unittest.end(env)

dedupe_shared_installs_test = unittest.make(_dedupe_shared_installs_test_impl)

def _shared_bdist_exclusions_test_impl(ctx):
    env = unittest.begin(ctx)

    def whls(*names):
        return {name + ".whl": "@{}//:whl".format(name) for name in names}

    mapped = shared_bdist_exclusions({
        # Same globs in a different order, with a duplicate: still agreeing.
        "a1": _install_cfg(whls("whl__a"), exclude_glob = ["**/*.rst", "**/tests"]),
        "a2": _install_cfg(whls("whl__a"), exclude_glob = ["**/tests", "**/*.rst", "**/tests"]),
        # Different globs: conflicting.
        "b1": _install_cfg(whls("whl__b"), exclude_glob = ["**/tests"]),
        "b2": _install_cfg(whls("whl__b", "whl__c")),
        # A missing wheel label (unresolved bdist) is skipped.
        "c1": _install_cfg({"none.whl": None}),
    })

    asserts.equals(env, {
        "whl__a": ["**/*.rst", "**/tests"],
        "whl__c": [],
    }, mapped.exclusions)
    asserts.equals(env, {"whl__b": True}, mapped.conflicting)

    return unittest.end(env)

shared_bdist_exclusions_test = unittest.make(_shared_bdist_exclusions_test_impl)

def _map_scc_installs_transitive_cycle_test_impl(ctx):
    env = unittest.begin(ctx)
    r, a, b = [("proj", name, "1", "__base__") for name in ["r", "a", "b"]]
    windows = "sys_platform == 'win32'"
    shared = "//overrides:shared"
    entries, members, deps = collect_build_deps({
        r: {a: {"": 1}},
        a: {b: {windows: 1}},
        b: {a: {"": 1}},
    })
    mapped = map_scc_installs(members, {r: "@r//:install", a: shared, b: shared})

    # R reaches A through an SCC edge, not A's package root. Its own install
    # cannot protect the shared override if B overwrites A's no-op marker.
    asserts.equals(
        env,
        {a: {shared: {"": 1, windows: 1}}},
        {dep: mapped[entries[dep]] for dep in deps[entries[r]]},
    )
    return unittest.end(env)

map_scc_installs_transitive_cycle_test = unittest.make(_map_scc_installs_transitive_cycle_test_impl)

def _map_scc_installs_conditional_union_test_impl(ctx):
    env = unittest.begin(ctx)
    a, b = [("proj", name, "1", "__base__") for name in ["a", "b"]]
    extra = ("proj", "a", "1", "extra")
    linux = "sys_platform == 'linux'"
    windows = "sys_platform == 'win32'"
    shared = "//overrides:shared"
    members = {
        "cycle": {a: {linux: 1}, b: {windows: 1}, extra: {"": 1}},
        "extra_only": {extra: {"": 1}},
    }
    mapped = map_scc_installs(members, {a: shared, b: shared})

    asserts.equals(env, {
        "cycle": {shared: {linux: 1, windows: 1}},
        "extra_only": {},
    }, mapped)

    # The merge must not add B's markers to A's original marker dictionary.
    asserts.equals(env, {linux: 1}, members["cycle"][a])
    return unittest.end(env)

map_scc_installs_conditional_union_test = unittest.make(_map_scc_installs_conditional_union_test_impl)

def _build_marker_graph_resolution_markers_test_impl(ctx):
    """Per-package resolution-markers gate incoming edges and split multi-record outgoing edges."""
    env = unittest.begin(ctx)
    darwin = "sys_platform == 'darwin'"
    linux = "sys_platform == 'linux'"
    win32 = "sys_platform == 'win32'"
    other = "sys_platform != 'darwin' and sys_platform != 'win32'"
    darwin_py312 = "python_full_version >= '3.12' and sys_platform == 'darwin'"
    darwin_py311 = "python_full_version < '3.12' and sys_platform == 'darwin'"

    lock = {
        "resolution-markers": [darwin, linux, win32],
        "package": [
            {
                "name": "backend",
                "version": "1.0.0",
                "source": {"virtual": "."},
                "dependencies": [
                    {"name": "torch", "version": "2.9.1"},
                    {"name": "torch", "version": "2.9.1+cu130"},
                    {"name": "torchvision", "version": "0.24.1"},
                ],
            },
            {
                "name": "torch",
                "version": "2.9.1",
                "source": {"registry": "https://pypi.org/simple"},
                "resolution-markers": [darwin_py312, darwin_py311],
            },
            {
                "name": "torch",
                "version": "2.9.1+cu130",
                "source": {"registry": "https://download.pytorch.org/whl/cu130"},
                "resolution-markers": [linux],
                "dependencies": [
                    {"name": "nvidia-cublas"},
                ],
            },
            {
                "name": "nvidia-cublas",
                "version": "13.0.0.19",
                "source": {"registry": "https://pypi.org/simple"},
            },
            {
                "name": "torchvision",
                "version": "0.24.1",
                "source": {"registry": "https://download.pytorch.org/whl/cu130"},
                "resolution-markers": [linux],
                "dependencies": [
                    {"name": "nvidia-helper"},
                ],
            },
            {
                "name": "torchvision",
                "version": "0.24.1",
                "source": {"registry": "https://pypi.org/simple"},
                "resolution-markers": [darwin],
                "dependencies": [
                    {"name": "pillow"},
                ],
            },
            {
                "name": "nvidia-helper",
                "version": "1.0.0",
                "source": {"registry": "https://pypi.org/simple"},
            },
            {
                "name": "pillow",
                "version": "11.0.0",
                "source": {"registry": "https://pypi.org/simple"},
            },
        ],
    }

    _, _, normalized = normalize_deps("lock", lock)
    graph = build_marker_graph("lock", normalized)

    backend = ("lock", "backend", "1.0.0", "__base__")
    torch_darwin = ("lock", "torch", "2.9.1", "__base__")
    torch_cuda = ("lock", "torch", "2.9.1+cu130", "__base__")
    cublas = ("lock", "nvidia_cublas", "13.0.0.19", "__base__")
    tv = ("lock", "torchvision", "0.24.1", "__base__")
    helper = ("lock", "nvidia_helper", "1.0.0", "__base__")
    pillow = ("lock", "pillow", "11.0.0", "__base__")

    expected_darwin_or = "({}) or ({})".format(darwin_py312, darwin_py311)
    asserts.equals(env, {expected_darwin_or: 1}, graph[backend][torch_darwin])
    asserts.equals(env, {linux: 1}, graph[backend][torch_cuda])
    asserts.equals(env, {"": 1}, graph[torch_cuda][cublas])
    asserts.equals(env, {"({}) or ({})".format(linux, darwin): 1}, graph[backend][tv])
    asserts.equals(env, {linux: 1}, graph[tv][helper])
    asserts.equals(env, {darwin: 1}, graph[tv][pillow])

    complete_lock = {
        "resolution-markers": [win32, darwin, other],
        "package": [
            {
                "name": "root",
                "version": "0.0.0",
                "source": {"virtual": "."},
                "dependencies": [{"name": "markupsafe"}],
            },
            {
                "name": "markupsafe",
                "version": "3.0.3",
                "source": {"registry": "https://pypi.org/simple"},
                "resolution-markers": [win32],
            },
            {
                "name": "markupsafe",
                "version": "3.0.3",
                "source": {"registry": "https://pypi.org/simple"},
                "resolution-markers": [darwin],
            },
            {
                "name": "markupsafe",
                "version": "3.0.3",
                "source": {"registry": "https://pypi.org/simple"},
                "resolution-markers": [other],
            },
        ],
    }
    _, _, norm_complete = normalize_deps("lock2", complete_lock)
    complete_graph = build_marker_graph("lock2", norm_complete)
    asserts.equals(
        env,
        {"": 1},
        complete_graph[("lock2", "root", "0.0.0", "__base__")][("lock2", "markupsafe", "3.0.3", "__base__")],
    )

    uv_torchvision_marker = (
        "(python_full_version >= '3.15' and platform_machine == 'aarch64' and platform_python_implementation == 'CPython' and sys_platform == 'linux') or " +
        "(python_full_version >= '3.12' and platform_machine != 'aarch64' and sys_platform == 'linux') or " +
        "(python_full_version >= '3.12' and platform_python_implementation != 'CPython' and sys_platform == 'linux')"
    )
    linux_x86_env = {
        "python_full_version": "3.12.4",
        "platform_machine": "x86_64",
        "platform_python_implementation": "CPython",
        "sys_platform": "linux",
    }
    linux_arm_env = {
        "python_full_version": "3.12.4",
        "platform_machine": "aarch64",
        "platform_python_implementation": "CPython",
        "sys_platform": "linux",
    }
    darwin_arm_env = {
        "python_full_version": "3.12.4",
        "platform_machine": "aarch64",
        "platform_python_implementation": "CPython",
        "sys_platform": "darwin",
    }
    asserts.true(env, evaluate(uv_torchvision_marker, env = linux_x86_env))
    asserts.false(env, evaluate(uv_torchvision_marker, env = linux_arm_env))
    asserts.false(env, evaluate(uv_torchvision_marker, env = darwin_arm_env))

    return unittest.end(env)

build_marker_graph_resolution_markers_test = unittest.make(
    _build_marker_graph_resolution_markers_test_impl,
)

def _select_sdist_test_impl(ctx):
    env = unittest.begin(ctx)
    pkg = {"name": "My_Pkg", "version": "1.0", "wheels": [{"url": "https://x/my_pkg-1.0-py3-none-any.whl"}]}
    sdist = "sdist-repo"
    no_build = {normalize_name("my-pkg"): True}

    # Without `no-build-package` the sdist is kept as a fallback.
    asserts.equals(env, (sdist, None), select_sdist(pkg, sdist, {}, {}, "//:uv.lock"))
    asserts.equals(env, (sdist, None), select_sdist(pkg, sdist, {"other": True}, {}, "//:uv.lock"))
    asserts.equals(env, (sdist, None), select_sdist(pkg, sdist, {}, no_build, "//:uv.lock"))

    # Names are compared normalized, and the sdist is dropped so only wheels install.
    asserts.equals(env, (None, None), select_sdist(pkg, sdist, no_build, {}, "//:uv.lock"))

    # Without a wheel the package cannot be installed at all.
    sdist_only = {"name": "My_Pkg", "version": "1.0"}
    asserts.equals(
        env,
        (None, "Package My_Pkg is in [tool.uv] no-build-package but lockfile //:uv.lock has no wheel for it"),
        select_sdist(sdist_only, sdist, no_build, {}, "//:uv.lock"),
    )

    # `no-binary-package` too rules out both ways to install it, sdist or not.
    conflict = "Package My_Pkg in lockfile //:uv.lock is in both [tool.uv] no-build-package and no-binary-package, so it can be neither built nor installed from a wheel"
    asserts.equals(env, (None, conflict), select_sdist(pkg, sdist, no_build, no_build, "//:uv.lock"))
    asserts.equals(env, (None, conflict), select_sdist(sdist_only, None, no_build, no_build, "//:uv.lock"))
    return unittest.end(env)

select_sdist_test = unittest.make(_select_sdist_test_impl)

def defs_test_suite():
    unittest.suite(
        "select_sdist_tests",
        select_sdist_test,
    )
    unittest.suite(
        "url_basename_tests",
        url_basename_test,
    )
    unittest.suite(
        "dynamic_version_tests",
        dynamic_version_test,
    )
    unittest.suite(
        "declared_console_script_tests",
        declared_console_script_test,
    )
    unittest.suite(
        "shared_install_key_tests",
        shared_install_key_test,
    )
    unittest.suite(
        "dedupe_shared_installs_tests",
        dedupe_shared_installs_test,
    )
    unittest.suite(
        "shared_bdist_exclusions_tests",
        shared_bdist_exclusions_test,
    )
    unittest.suite(
        "map_scc_installs_tests",
        map_scc_installs_transitive_cycle_test,
        map_scc_installs_conditional_union_test,
    )
    unittest.suite(
        "build_marker_graph_resolution_markers_tests",
        build_marker_graph_resolution_markers_test,
    )
