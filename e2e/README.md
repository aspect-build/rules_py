# End-to-end testing

`e2e/` is **not** a single Bazel workspace — it's a container of sibling workspaces.
Every immediate subdirectory has its own `MODULE.bazel` and is its own workspace, split
by the one distinction that matters: *does the test share one module graph, or does it
need its own?*

(User-facing usage examples live separately under `//examples`, not here.)

## `cases/` — the generic shared workspace

`e2e/cases/` is the big shared workspace. Most integration tests live here as packages
that participate in its `MODULE.bazel` (via an `setup.MODULE.bazel` fragment or by
reusing shared repos), built by `bazel test //...` from within `e2e/cases`. A few carry
a `test.sh` for failure / `bazel run` assertions. See `cases/README.md`.

## `e2e/<name>/` — isolated workspaces

Every other subdirectory is a self-contained workspace with its own `MODULE.bazel`,
resolving against a *different* module graph on purpose, driven by its own `test.sh`
(nested bazel): `interpreter-runtime-metadata` (a pre-release interpreter),
`interpreter-toolchain-settings` (a conflicting toolchain declaration),
`interpreter-input-validation` (an intentionally-invalid config),
`interpreter-build-config` (invalid `build_config` fixtures in sibling `root-*/`
modules, asserting module-extension evaluation failures). The latter three are
config-flag / failure-assertion / nested-module checks that `bazel test //...` can't
express; `interpreter-runtime-metadata` and `interpreter-build-config` also have
ordinary `//...` tests.

`rules-python-interop` carries both directions of rules_py ↔ rules_python interop in
one module, split by Python version so neither side's toolchains shadow the other's
(see its `MODULE.bazel`): rules_py rules on a rules_python-provisioned 3.11, and
rules_python's consumer rules (`current_py_toolchain`, `py_console_script_binary`,
`py_zipapp_binary`, a pip hub) on rules_py-provisioned interpreters everywhere else.

`precompile` runs its `//...` once per `--@rules_py//py:precompile` mode (CI's
default run covers `off`, its `test.sh` the other two) and checks what each mode
ships at runtime: the loaders a binary, its image and explicit-mode tests report,
tests that still find their tests by file name under `sourceless`, the pex refusing
a sourceless binary, `bazel coverage` of a sourceless test, and the checked-hash
validation of bytecode reused from rules_python. It needs a module of its own for
the `@rules_python` libraries that precompile themselves.

`rules-python-provider-compat` is separate because it needs a module-wide flag the
workspace above must not carry: its `.bazelrc` turns on the rules_python provider
compatibility layer, so rules_python `py_*` targets can depend on a rules_py `py_library`.
Its `test.sh` asserts the same dependency is rejected with the flag off.

`lazy-deps` is separate because it needs `--experimental_dormant_deps`, which the
workspace above must not carry: its `.bazelrc` turns it on, so `lazy_deps`
become dormant dependencies of each library's `.lazy` node. Its
`test.sh` asserts that the same cycle fails as eager deps and without the flag.

`rules-lint-ty` type-checks rules_py targets with aspect_rules_lint's ty aspect,
proving that `type_deps` resolve for ty while staying out of the runnable
program. It needs the same compatibility flag, since rules_lint reads
rules_python's `PyInfo`.

`rules-python-protobuf` contains protobuf's native `py_proto_library` and
rules_proto_grpc_python consumer tests. Keeping both generators here prevents
their rules_python/protobuf dependency graph from leaking into the main test module.

`crossbuild` covers `pep517_native_whl`'s cross-compilation path across the
PEP 517 backends, each with more than one real package so no backend's cross
support rests on a single case: setuptools/distutils C extensions
(`pycross-geohash`, `pycross-psutil`, `pycross-msgpack`, `pycross-setuptools`),
meson-python (`pycross-meson`, `pycross-numpy`), scikit-build-core/CMake
(`pycross-cmake`, `pycross-jdk` — the latter also needing a JDK and a
hermetically vendored Apache Ant) and maturin/PyO3 (`pycross-rust`).
Every case builds for linux/amd64 and linux/arm64; in-suite verification is
structural (`Tag:` metadata, ELF arch of every bundled `.so`), and the
non-Rust cases export a wheel bundle that CI installs and runs on NATIVE
amd64 and arm64 runners — no emulation in the verdict. The suites are isolated from
`e2e/cases` because their hubs need package-specific configuration
(`default_build_dependencies`, pre-build patches, a larger `resource_set`)
that would otherwise leak onto unrelated packages sharing the hub. On a macOS
host, `test.sh` additionally cross-builds `pycross-geohash` for macOS amd64
(a manual target: the platform transition always resolves to os:macos, so
`target_compatible_with` cannot tell hosts apart).

Each isolated workspace points back at repo-root rules_py with
`local_path_override(path = "../..")`.

## How CI drives all of this

`.github/workflows/ci-workflows.yaml` gives every workspace its own test-matrix job.
Each job runs `aspect test //...` first, then its `test.sh` (if it has one):

- `e2e/cases` — `//...` (every shared case) then `cases/test.sh` (aggregates the
  shared-workspace script cases: assert-a-build-fails / need-a-real-`bazel run`).
- `interpreter-runtime-metadata` — `//...` then `test.sh`.
- `rules-python-interop` — `//...` then `test.sh` (the exec-tools version sweep needs a
  top-level `bazel run` under each version flag).
- `interpreter-toolchain-settings`, `interpreter-input-validation` — `//...` runs a
  dumb `build_test` smoke target, then `test.sh` does the real work (config-flag /
  failure-assertion / nested-module checks that can't be `sh_test`s under `//...`).
- `interpreter-build-config` — `//...` asserts a valid `build_config` resolves and
  runs, then `test.sh` asserts the invalid `root-*/` fixtures fail extension
  evaluation.
