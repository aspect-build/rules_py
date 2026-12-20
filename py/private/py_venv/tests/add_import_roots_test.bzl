"""Tests that add_import_roots leaves the Args untouched without Windows wheels."""

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//py/private/py_venv:venv.bzl", "add_import_roots")

def _fake_args():
    calls = []
    return struct(
        calls = calls,
        add_all = lambda values, **kwargs: calls.append((values, kwargs)),
    )

def _map(imp):
    return imp

def _other(imp):
    return imp

def _no_listed_wheels_test_impl(ctx):
    env = unittest.begin(ctx)
    args = _fake_args()
    add_import_roots(args, "roots", {}, other_map_each = _other, format_each = "R\t%s")
    asserts.equals(env, [("roots", {"format_each": "R\t%s"})], args.calls)

    args = _fake_args()
    add_import_roots(args, "roots", {}, map_each = _map, other_map_each = _other)
    asserts.equals(env, [("roots", {"map_each": _map, "allow_closure": True})], args.calls)
    return unittest.end(env)

_no_listed_wheels_test = unittest.make(_no_listed_wheels_test_impl)

def _listed_wheels_test_impl(ctx):
    env = unittest.begin(ctx)
    args = _fake_args()
    add_import_roots(args, "roots", {"a": None, "b": None}, other_map_each = _other, format_each = "R\t%s")
    asserts.equals(env, [
        (["a", "b"], {"format_each": "R\t%s"}),
        ("roots", {"map_each": _other, "allow_closure": True, "format_each": "R\t%s"}),
    ], args.calls)
    return unittest.end(env)

_listed_wheels_test = unittest.make(_listed_wheels_test_impl)

def add_import_roots_test_suite(name):
    unittest.suite(name, _no_listed_wheels_test, _listed_wheels_test)
