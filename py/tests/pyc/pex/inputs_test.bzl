"""The PEX action of a `pycache` binary takes none of the bytecode it never packages."""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")

_PRECOMPILE = str(Label("//py:precompile"))

def _pex_inputs_test_impl(ctx):
    env = analysistest.begin(ctx)
    actions = [a for a in analysistest.target_actions(env) if a.mnemonic == "PyPex"]
    asserts.equals(env, 1, len(actions), "one PyPex action")
    inputs = [f.short_path for f in actions[0].inputs.to_list()]
    asserts.true(env, any([path.endswith("/mod.py") for path in inputs]), "the sources are inputs")
    pyc = [path for path in inputs if path.endswith(".pyc")]
    asserts.equals(env, [], pyc, "bytecode in the PyPex inputs")
    return analysistest.end(env)

pex_inputs_test = analysistest.make(_pex_inputs_test_impl)

pex_flag_inputs_test = analysistest.make(
    _pex_inputs_test_impl,
    config_settings = {_PRECOMPILE: "pycache"},
)
