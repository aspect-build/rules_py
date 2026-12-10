"""Test rules that run an existing test or binary under one build flag.

Each rule from `make_flag_transition_test` has its own transition, since a
transition's outputs are fixed when it is created.
"""

def _flag_transition_test_impl(ctx):
    binary = ctx.attr.binary[0]
    executable = ctx.actions.declare_file(ctx.label.name)
    ctx.actions.symlink(
        output = executable,
        target_file = binary[DefaultInfo].files_to_run.executable,
        is_executable = True,
    )
    providers = [DefaultInfo(
        executable = executable,
        runfiles = binary[DefaultInfo].default_runfiles,
    )]
    if RunEnvironmentInfo in binary:
        providers.append(binary[RunEnvironmentInfo])
    return providers

def make_flag_transition_test(flag, value, doc):
    """Returns a test rule that runs `binary` with `flag` set to `value`.

    Call it at the top level of a .bzl file and assign the result.

    Args:
      flag: the build setting label, as a string.
      value: the value to set it to.
      doc: the returned rule's doc.

    Returns:
      A test rule with one mandatory attribute, `binary`.
    """

    def _transition_impl(_settings, _attr):
        return {flag: value}

    return rule(
        implementation = _flag_transition_test_impl,
        doc = doc,
        test = True,
        attrs = {
            "binary": attr.label(
                cfg = transition(
                    implementation = _transition_impl,
                    inputs = [],
                    outputs = [flag],
                ),
                executable = True,
                mandatory = True,
            ),
            "_allowlist_function_transition": attr.label(
                default = "@bazel_tools//tools/allowlists/function_transition_allowlist",
            ),
        },
    )
