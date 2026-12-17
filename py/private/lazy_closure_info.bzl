"""Closure provider carried by rules_py targets for lazy_deps and dormant type_deps checks."""

PyLazyClosureInfo = provider(
    doc = """What the closure check of an executable compares, carried by the real `py_library`.

Materialization follows one lazy edge only (a materializer that reads what
another one materialized crashes Bazel, bazelbuild/bazel#33229), so `lazy_deps` must list the
transitive closure of a library's deferred imports. An executable checks that
every library whose `lazy_deps` its lazy graph materializes has them in its
runtime closure.""",
    fields = {
        "present": "depset of the label strings of the libraries in this target's runtime closure: itself and its deps.",
        "required": "depset of struct(owner, dep): each library of the closure the lazy graph follows to, with each label of its own `lazy_deps`.",
        "dormant_type_owners": "depset of label strings of libraries in this target's closure whose dormant `type_deps` have not been materialized onto `PyInfo`.",
    },
)
