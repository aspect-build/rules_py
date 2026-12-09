"""Bytecode is compiled only when the exec interpreter matches the target runtime."""

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//py/private:pyc.bzl", "pyc_compatible")

def _version(major, minor, micro = 0, releaselevel = "final", serial = 0):
    return struct(major = major, minor = minor, micro = micro, releaselevel = releaselevel, serial = serial)

def _pyc_compatible_test_impl(ctx):
    env = unittest.begin(ctx)
    asserts.true(env, pyc_compatible(_version(3, 13, 1), _version(3, 13, 7)), "same minor, other micro")
    asserts.false(env, pyc_compatible(_version(3, 11), _version(3, 14)), "other minor")
    asserts.false(env, pyc_compatible(_version(3, 14, 0, "candidate", 1), _version(3, 14)), "prerelease target")
    asserts.true(env, pyc_compatible(_version(3, 12), None), "exec without version info")
    return unittest.end(env)

pyc_compatible_test = unittest.make(_pyc_compatible_test_impl)
