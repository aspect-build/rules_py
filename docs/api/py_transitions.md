<!-- Generated with Stardoc: http://skydoc.bazel.build -->

Transitions for dependency edges that must discard a caller's Python settings.

`reset_python_flags_transition` restores the inherited `python_version`,
`freethreaded` and `dep_group` values captured by a Python terminal, including
the equivalent rules_python flags, and clears their internal baselines. Use it
on a native generator that does not need the caller's Python environment. It
does not change the target platform or any other build settings. Do not use it
for Python environments or tools that need the selected Python flags. It does
not compose with another rule transition.

```starlark
load("@rules_py//py:transitions.bzl", "reset_python_flags_transition")

native_generator = rule(
    implementation = _native_generator_impl,
    attrs = {"tool": attr.label(cfg = "exec")},
    cfg = reset_python_flags_transition,
)
```

