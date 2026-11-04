"""Builds the `pyc` output group of `deps` under a given invalidation mode."""

def _invalidation_mode_transition_impl(_settings, attr):
    return {"//py:pyc_invalidation_mode": attr.invalidation_mode}

_invalidation_mode_transition = transition(
    implementation = _invalidation_mode_transition_impl,
    inputs = [],
    outputs = ["//py:pyc_invalidation_mode"],
)

def _pyc_with_mode_impl(ctx):
    return DefaultInfo(files = depset(transitive = [
        dep[OutputGroupInfo].pyc
        for dep in ctx.attr.deps
    ]))

pyc_with_mode = rule(
    implementation = _pyc_with_mode_impl,
    attrs = {
        "deps": attr.label_list(cfg = _invalidation_mode_transition),
        "invalidation_mode": attr.string(mandatory = True),
    },
)
