"""Each source compiles in one action whose outputs are both its `__pycache__/` and its colocated bytecode."""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")

def _one_compile_per_source_test_impl(ctx):
    env = analysistest.begin(ctx)
    actions = [a for a in analysistest.target_actions(env) if a.mnemonic == "PyCompile"]
    asserts.equals(env, 1, len(actions), "one PyCompile action for the one source")
    outputs = sorted([f.short_path.rsplit("/", 2)[-2] + "/" + f.basename for f in actions[0].outputs.to_list()])
    asserts.equals(env, 2, len(outputs), "both bytecode files from that action")
    asserts.true(env, outputs[0].startswith("__pycache__/libmod."), outputs[0])
    asserts.true(env, outputs[1].endswith("/libmod.pyc"), outputs[1])
    return analysistest.end(env)

one_compile_per_source_test = analysistest.make(_one_compile_per_source_test_impl)
