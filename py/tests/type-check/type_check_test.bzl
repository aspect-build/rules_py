"""Analysis tests for type checking."""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")

# Resolved here so the label is canonical by the time skylib's transition,
# defined in another repo, receives it.
_TYPE_CHECK = str(Label("//py/private/type_check:type_check_flag"))
_TYPE_CHECK_CONFIG = str(Label("//py/private/type_check:config"))

def _type_check_actions(env):
    return [a for a in analysistest.target_actions(env) if a.mnemonic == "PyTypeCheck"]

def _first_index(argv, fragment):
    for i, arg in enumerate(argv):
        if fragment in arg:
            return i
    return -1

def _checked_test_impl(ctx):
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    if AnalysisFailureInfo in target:
        errors = "\n".join([c.message for c in target[AnalysisFailureInfo].causes.to_list()])
        analysistest.fail(env, "expected target_under_test analysis to succeed, got:\n{}".format(errors))
        return analysistest.end(env)
    actions = _type_check_actions(env)
    asserts.equals(env, 1, len(actions), "expected one PyTypeCheck action")
    if actions:
        argv = actions[0].argv
        asserts.true(
            env,
            argv[0].endswith("/ty") or argv[0].endswith("/ty.exe"),
            "expected ty to run directly, got {}".format(argv[0]),
        )
        for expected in ctx.attr.argv:
            asserts.true(env, expected in argv, "{} is missing from {}".format(expected, argv))
        for fragment in ctx.attr.argv_fragments:
            asserts.true(
                env,
                any([fragment in arg for arg in argv]),
                "no argument contains {}: {}".format(fragment, argv),
            )
        for fragment in ctx.attr.absent_fragments:
            asserts.false(
                env,
                any([fragment in arg for arg in argv]),
                "some argument contains {}: {}".format(fragment, argv),
            )
        positions = [_first_index(argv, fragment) for fragment in ctx.attr.argv_order]
        asserts.true(
            env,
            -1 not in positions and positions == sorted(positions),
            "arguments containing {} aren't in that order: {}".format(ctx.attr.argv_order, argv),
        )

        # Bazel merges the deps' validation outputs into the target's own.
        validation = target[OutputGroupInfo]._validation.to_list()
        for log in actions[0].outputs.to_list():
            asserts.true(env, log in validation, "{} is missing from _validation".format(log))
    return analysistest.end(env)

_CHECKED_ATTRS = {
    "absent_fragments": attr.string_list(doc = "Substrings no argument may contain."),
    "argv": attr.string_list(doc = "Arguments the action must contain."),
    "argv_fragments": attr.string_list(doc = "Substrings some argument must contain."),
    "argv_order": attr.string_list(doc = "Substrings whose first matching arguments must appear in this order."),
}

def _make_checked_test(config_settings = {}):
    return analysistest.make(
        _checked_test_impl,
        attrs = _CHECKED_ATTRS,
        config_settings = dict({_TYPE_CHECK: True}, **config_settings),
        expect_failure = True,
    )

checked_test = _make_checked_test()

config_test = _make_checked_test({
    _TYPE_CHECK_CONFIG: str(Label("//py/tests/type-check:custom.ty.toml")),
})

def _unchecked_test_impl(ctx):
    env = analysistest.begin(ctx)
    asserts.equals(env, [], _type_check_actions(env), "expected no PyTypeCheck action")
    return analysistest.end(env)

unchecked_test = analysistest.make(
    _unchecked_test_impl,
    config_settings = {_TYPE_CHECK: True},
)

flag_off_test = analysistest.make(
    _unchecked_test_impl,
    config_settings = {_TYPE_CHECK: False},
)
