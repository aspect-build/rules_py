"""Unit tests for the public `//py:wheel_layout.bzl` API."""

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//py:wheel_layout.bzl", "derive_wheel_layout")

def _derive_wheel_layout_test_impl(ctx):
    env = unittest.begin(ctx)

    layout = derive_wheel_layout([
        "regular/__init__.py",
        "regular/_speedups.so.1",
        "single.py",
        "ns/sub/__init__.py",
        "ns/sub/_ext.cpython-312-x86_64-linux-gnu.so",
        "ns/leaf.py",
        "pkg-1.0.dist-info/METADATA",
        # Escape and malformed paths must be ignored.
        "",
        "/abs.py",
        "../bin/cli",
        "./rel.py",
        "ns/../escape.py",
        "trailing/",
    ])
    asserts.equals(env, ["ns", "pkg-1.0.dist-info", "regular", "single.py"], layout.top_levels)
    asserts.equals(env, ["ns", "regular"], layout.top_level_dirs)
    asserts.equals(env, ["ns"], layout.namespace_top_levels)
    asserts.equals(env, ["ns/leaf.py", "ns/sub"], layout.namespace_entries)
    asserts.equals(env, [], layout.namespace_dirs)
    asserts.equals(env, ["ns/sub"], layout.regular_roots)
    asserts.equals(env, ["ns", "ns/sub", "regular"], layout.native_roots)

    empty = derive_wheel_layout([])
    for field in (
        "top_levels",
        "top_level_dirs",
        "namespace_top_levels",
        "namespace_entries",
        "namespace_dirs",
        "regular_roots",
        "native_roots",
    ):
        asserts.equals(env, [], getattr(empty, field), field)

    return unittest.end(env)

_derive_wheel_layout_test = unittest.make(_derive_wheel_layout_test_impl)

def wheel_layout_test_suite(name = "wheel_layout_tests"):
    unittest.suite(
        name,
        _derive_wheel_layout_test,
    )
