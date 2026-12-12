"""Analysis tests for type checking interaction with lazy_deps."""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")

_TYPE_CHECK = str(Label("@rules_py//py/private/type_check:type_check_flag"))

def _type_check_actions(env):
    return [a for a in analysistest.target_actions(env) if a.mnemonic == "PyTypeCheck"]

def _unchecked_test_impl(ctx):
    env = analysistest.begin(ctx)
    asserts.equals(env, [], _type_check_actions(env), "expected no PyTypeCheck action")
    return analysistest.end(env)

unchecked_test = analysistest.make(
    _unchecked_test_impl,
    config_settings = {_TYPE_CHECK: True},
)

def _checked_test_impl(ctx):
    env = analysistest.begin(ctx)
    actions = _type_check_actions(env)
    asserts.equals(env, 1, len(actions), "expected one PyTypeCheck action")
    if actions:
        argv = actions[0].argv
        for fragment in ctx.attr.argv_fragments:
            asserts.true(
                env,
                any([fragment in arg for arg in argv]),
                "no argument contains {}: {}".format(fragment, argv),
            )
    return analysistest.end(env)

checked_test = analysistest.make(
    _checked_test_impl,
    attrs = {
        "argv_fragments": attr.string_list(doc = "Substrings some argument must contain."),
    },
    config_settings = {_TYPE_CHECK: True},
)
