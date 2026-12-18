"""Unit tests for interpreter_options flag scanning in py_semantics.bzl."""

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//py/private:py_semantics.bzl", "semantics")

def _find_bundled_flag_positive_test_impl(ctx):
    env = unittest.begin(ctx)
    cases = [
        (["-S"], "-S"),
        (["-bS"], "-bS"),
        (["-IS"], "-IS"),
        (["-OOS"], "-OOS"),
        (["-SbW", "ignore"], "-SbW"),
        (["-W", "ignore", "-S"], "-S"),
        (["-X", "dev", "-S"], "-S"),
        (["-W", "-S", "-S"], "-S"),
        (["-bWS", "-S"], "-S"),
        (["--check-hash-based-pycs", "always", "-S"], "-S"),
    ]
    for opts, expected in cases:
        asserts.equals(
            env,
            expected,
            semantics.find_bundled_flag(opts, "S"),
            "options = {}".format(opts),
        )
    return unittest.end(env)

find_bundled_flag_positive_test = unittest.make(_find_bundled_flag_positive_test_impl)

def _find_bundled_flag_negative_test_impl(ctx):
    env = unittest.begin(ctx)
    cases = [
        [],
        ["-O"],
        ["-b"],
        ["-"],
        ["-Wignore::SyntaxWarning"],
        ["-bWS"],
        ["-X S"],
        ["-X", "S"],
        ["-W", "-S"],
        ["-bW", "-S"],
        ["-X", "-S"],
        ["-bX", "-S"],
        ["--", "-S"],
        ["-c", "pass", "-S"],
        ["-m", "http.server", "-S"],
        ["-b2S"],
        ["--Site"],
    ]
    for opts in cases:
        asserts.equals(
            env,
            None,
            semantics.find_bundled_flag(opts, "S"),
            "options = {}".format(opts),
        )
    return unittest.end(env)

find_bundled_flag_negative_test = unittest.make(_find_bundled_flag_negative_test_impl)

def interpreter_options_test_suite(name = "interpreter_options_tests"):
    unittest.suite(
        name,
        find_bundled_flag_positive_test,
        find_bundled_flag_negative_test,
    )
