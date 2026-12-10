# Lazy and type-only dependencies

Python lets a module import another one inside a function body, or only under
`if TYPE_CHECKING:`. The cycles these imports close never run at import time,
so large codebases use them on purpose, often to break exactly those cycles.
Bazel, however, requires an acyclic target graph, and a BUILD generator that
reads imports from the AST puts every import in `deps`, so the cycle comes
back as `cycle in dependency graph`.

`py_library` accepts two attributes for these imports:

- `lazy_deps`: libraries imported inside function bodies, needed at run time.
- `type_deps`: libraries imported under `if TYPE_CHECKING:`, needed only for
  type checking.

Both may form cycles. Binaries, tests and venvs get every library `lazy_deps`
names in their runfiles, so a deferred import resolves hermetically; type
checkers see `type_deps` through `PyInfo` and `ImportDirsInfo`, while runs never
do.

A library cannot consume its own `type_deps`: consuming means depending, and a
library that depended on a module importing it back would be the cycle Bazel
rejects. Under `--experimental_dormant_deps`, a `py_library` with `lazy_deps` or
`type_deps` skips [built-in type checking](type-checking.md) by default (an
explicit `type_check = True` overrides), because its dormant imports only exist
once an executable materializes them. They are consumed by a terminal target,
one nothing else depends on: a `py_binary` or `py_test` materializes them into
`PyInfo.transitive_pyi_files`, `PyInfo.pyi_imports` and
`ImportDirsInfo.pyi_import_dirs` — feeding `--@rules_py//py:type_check` on the
executable the same way `pyi_deps` do — and a `py_venv` carries them in the same
fields of `VirtualenvInfo` and `ImportDirsInfo`.

## Requirements

This builds on Bazel's dormant dependencies, available in Bazel 8 and 9 behind
an experimental flag, and is opt-in with a flag of rules_py:

```
common --experimental_dormant_deps
common --@rules_py//py:enable_lazy_deps
```

Bazel's flag and its API are experimental and may change. Without both flags,
nothing is dormant: `lazy_deps` join `deps` and `type_deps` join `pyi_deps`,
so a graph without cycles behaves exactly as before and a cyclic one fails as
it always did. With `--experimental_dormant_deps` alone, libraries declare
their nodes but no executable reads them, so no target needs a `.lazy` node
next to it. Users who never set `--experimental_dormant_deps` see no new
targets.

## Usage

```starlark
load("@rules_py//py:defs.bzl", "py_library", "py_test")

py_library(
    name = "orders",
    srcs = ["orders.py"],
    deps = [":init"],              # top-level imports: real edges, must be acyclic
    lazy_deps = [":customers"],    # imports inside functions: may form cycles
    type_deps = [":types"],        # `if TYPE_CHECKING:` imports
)

py_library(
    name = "customers",
    srcs = ["customers.py"],
    deps = [":init"],
    lazy_deps = [":orders"],
)

py_test(
    name = "shop_test",
    srcs = ["shop_test.py"],
    deps = [":orders"],            # customers comes from the lazy_deps of orders
)
```

`py_binary`, `py_test`, `py_venv` and the test macros take no new attribute.
Image layers (`py_image_layer`) and PEX files (`py_pex_binary`) carry the
materialized libraries like any other dependency. A complete workspace is in
[`examples/lazy_deps`](../examples/lazy_deps).

## The transitive closure requirement

An executable materializes the `lazy_deps` of the libraries it reaches through
`deps`, one edge deep: Bazel cannot yet chain materializations
([bazelbuild/bazel#33229](https://github.com/bazelbuild/bazel/issues/33229), fix
proposed in [bazelbuild/bazel#33162](https://github.com/bazelbuild/bazel/pull/33162)). If `orders`
lazily imports `customers` and `customers` lazily imports `billing`, then
`lazy_deps` of `orders` must list both `:customers` and `:billing`. A generator
that knows the whole import graph can flatten it; hand-written BUILD files
rarely need more than one level.

A missing entry fails analysis instead of raising `ImportError` at run time:

```
@@//shop:_shop_test.venv: lazy_deps are materialized one edge deep
(https://github.com/bazelbuild/bazel/issues/33229), so they must list the
transitive closure of deferred imports. These libraries are lazily imported by
others in the closure but are in no lazy_deps or deps this target reaches:
  @@//shop:billing (in lazy_deps of @@//shop:customers)
Add them to lazy_deps of the library that lazily imports the first library of each chain.
```

Labels in the message are printed in canonical form (`@@//pkg:name`).

## How it works

With `--experimental_dormant_deps`, the `py_library` macro also declares `<name>.lazy`, a node that
holds `lazy_deps` and `type_deps` as dormant dependencies and points at the
`.lazy` nodes of the library's `deps`, so each node summarizes everything
reachable through top-level imports. The node is tagged `manual` and builds
nothing. With `--@rules_py//py:enable_lazy_deps`, executables read the nodes
of their `deps` and materialize the libraries they name.

A node can only point at other nodes, never at a real library, so it finds the
node of a dependency by name: `<dep>.lazy`.

- Every `py_library`, `py_unpacked_wheel`, `py_binary` and `py_test` (with
  `py_pytest_test` and `py_unittest_test`) declares one, since `deps` may name
  a binary or a test too.
- Dependencies from other repositories (wheels from `uv`, rules_python targets,
  other modules) are skipped.
- A dependency of the same package that is already declared without a node
  (a `genrule`, a proto or rules_python target) is skipped too.
- With `--@rules_py//py:enable_lazy_deps`, any other dependency in your
  repository, such as an `alias` or a
  rules_python or proto target of another package, or one declared further
  down the same file, needs a node next to it. Declare one as an alias,
  either to the node of what it wraps or to the empty node:

  ```starlark
  alias(
      name = "generated_pb.lazy",
      actual = "@rules_py//py:no_lazy_graph",
      tags = ["manual"],
  )
  ```

## Limitations

- `deps` given as a `select()` contribute no node: the attribute that holds the
  nodes cannot be configurable. Executables with a `select()` in `deps`
  materialize nothing through it, and the closure check does not look behind
  it either: what the libraries there import lazily fails at run time.
- Libraries from other repositories do not propagate their own `lazy_deps`,
  and the closure check skips them for the same reason: their deferred imports
  fail at run time.
- Materialization is one edge deep, hence the closure requirement above.
- `type_deps` are not closure-checked: a gap only hides types and never breaks
  a run.
- `bazel query` does not see lazy edges; they exist only where they are
  materialized.
- Cycles between top-level imports still need one target per cycle or a
  refactor.

## Generating BUILD files

The ruleset does not classify imports; the BUILD generator does. Gazelle's
Python plugin puts every import in `deps` today, so it needs a classification
step (a fork, a post-processing pass, or a custom language extension) before
it can emit these attributes. Users who already use `# gazelle:map_kind
py_library py_library @rules_py//py:defs.bzl` keep the same kind: the macro
accepts `lazy_deps` and `type_deps`.

What the generator should emit:

- Top-level imports go to `deps`; imports inside a function body go to
  `lazy_deps`; imports under `if TYPE_CHECKING:` go to `type_deps`.
- An import that is both top level and deferred somewhere else stays in
  `deps`.
- `lazy_deps` hold the transitive closure through other lazy edges.
- Remaining cycles among top-level imports are grouped into one target per
  strongly connected component.
