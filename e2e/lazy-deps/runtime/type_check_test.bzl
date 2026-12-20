"""Analysis tests for type checking interaction with lazy_deps."""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")

_TYPE_CHECK = str(Label("@rules_py//py/private/type_check:type_check_flag"))
_ENABLE_LAZY_DEPS = str(Label("@rules_py//py:enable_lazy_deps"))
_EMIT_RULES_PYTHON_PROVIDERS = str(Label("@rules_py//py:emit_rules_python_providers"))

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

unchecked_with_rules_python_providers_test = analysistest.make(
    _unchecked_test_impl,
    config_settings = {
        _TYPE_CHECK: True,
        _EMIT_RULES_PYTHON_PROVIDERS: True,
    },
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
        if ctx.attr.argv_order:
            positions = []
            for fragment in ctx.attr.argv_order:
                matches = [i for i, arg in enumerate(argv) if arg == fragment or arg.endswith(fragment)]
                asserts.true(env, bool(matches), "no argument matches {}: {}".format(fragment, argv))
                if matches:
                    positions.append(matches[0])
            for i in range(len(positions) - 1):
                asserts.true(
                    env,
                    positions[i] < positions[i + 1],
                    "expected {} before {} in {}".format(ctx.attr.argv_order[i], ctx.attr.argv_order[i + 1], argv),
                )
    return analysistest.end(env)

_CHECKED_ATTRS = {
    "argv_fragments": attr.string_list(doc = "Substrings some argument must contain."),
    "argv_order": attr.string_list(doc = "Substrings that must appear in this order in argv."),
}

checked_test = analysistest.make(
    _checked_test_impl,
    attrs = _CHECKED_ATTRS,
    config_settings = {_TYPE_CHECK: True},
)

checked_without_lazy_deps_test = analysistest.make(
    _checked_test_impl,
    attrs = _CHECKED_ATTRS,
    config_settings = {
        _TYPE_CHECK: True,
        _ENABLE_LAZY_DEPS: False,
    },
)
