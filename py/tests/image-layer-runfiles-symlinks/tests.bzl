"""Analysis tests for runfiles symlink handling in py_image_layer."""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")

def _find_action(actions, mnemonic):
    matches = [a for a in actions if a.mnemonic == mnemonic]
    if len(matches) != 1:
        fail("expected exactly 1 {} action, found {}".format(mnemonic, len(matches)))
    return matches[0]

def _conflict_validates_mtree_test_impl(ctx):
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    validate = _find_action(target.actions, "PyImageLayerValidate")
    asserts.true(
        env,
        "--mtree" in validate.argv,
        "conflicting runfiles symlinks must pass --mtree to PyImageLayerValidate: {}".format(validate.argv),
    )
    return analysistest.end(env)

conflict_validates_mtree_test = analysistest.make(_conflict_validates_mtree_test_impl)

def _no_conflict_skips_mtree_test_impl(ctx):
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    validate = _find_action(target.actions, "PyImageLayerValidate")
    asserts.false(
        env,
        "--mtree" in validate.argv,
        "non-conflicting single-binary image must not pass --mtree to PyImageLayerValidate: {}".format(validate.argv),
    )
    return analysistest.end(env)

no_conflict_skips_mtree_test = analysistest.make(_no_conflict_skips_mtree_test_impl)
