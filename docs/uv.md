# `rules_py//uv`

`rules_py` provides an alternative to the venerable `rules_python`
`pip.parse` implementation, which leverages the
[uv](https://github.com/astral-sh/uv) lockfiles instead of `requirements.txt` to
configure PyPi dependencies.

Our uv is a drop-in replacement for basic `pip.parse` usage, but provides a
number of additional features.

**Dependency groups** - Uv supports [PEP 735 dependency
groups](https://peps.python.org/pep-0735/): each `[dependency-groups]` entry
in your `pyproject.toml` registers as a named group your build can switch
between. Flip the `--@<hub>//dep_group=<name>` flag, or set
`dep_group="<name>"` on a `py_binary` / `py_test` target.

**Effortless Crossbuilds** - Uv delays building and installing packages until
the build is configured. This allows uv to build your requirements in crossbuild
configurations, such as going from a Darwin macbook to a Linux container image
using only the normal Bazel `platforms` machinery.

**Correct source builds** - Because uv performs package source builds as a
normal part of your build, it's able to use hermetic or even source built Python
toolchains in addition to Bazel-defined dependencies and C compilers. Future
support for sysroots is planned. Due to its phasing, `pip.parse` is stuck doing
all this non-hermetically.

**Editable requirements** - Uv provides an `uv.override_requirement()` tag which
allows locked requirements to be replaced with 1stparty Bazel `py_library`
targets. This lets you substitute in vendored code, use custom build actions to
produce library files, or just iterate on patches easily.

**Lightning fast configuration** - The only work uv has to do at repository time
is reading toml files. Downloads and builds all happen lazily.

**Platform independence** - No more need to separate `requirements_mac`,
`requirements_linux` and `requirements_windows` or your build exploding because
you `query`-ed a platform incompatible requirement. Uv can always configure all
of your requirements, and all hub labels are always available.

**Mirror friendly** - Relying on uv's locked dependency graph allows the
extension to only use the Bazel downloader, ensuring compatibility with private
or mirrored wheels.

**Automatic cycle support** - Requirement dependency cycles such as those in
Airflow are automatically detected and resolved. User intervention is no longer
required.

## Quickstart

The first step is to generate a `uv.lock` file. In contrast to a conventional
`requirements.txt`, the uv lockfile contains both the dependency graph between
requirements and detailed information about the wheels and sdists.

The `uv_bin.toolchain()` tag below registers a Bazel-managed `uv`, so you can
invoke it via `bazel run @uv -- …` without installing `uv` globally. From a
workspace that already has a `pyproject.toml`:

```shell
bazel run @uv -- lock
```

If you're migrating from `requirements.txt`, use uv's own import flow to
create a `pyproject.toml` and seed it:

```shell
bazel run @uv -- init --no-workspace
bazel run @uv -- add -r requirements_lock.txt
```

We can now use the lockfile to configure our build.

This configuration declares a dependency hub, creates two dependency groups
(`default` and `vendored_say`), and shows how to use `uv.override_package`
to swap a locked requirement (`cowsay`) for a local one.

```starlark
# MODULE.bazel
bazel_dep(name = "rules_py", version = "<version>")  # See https://github.com/aspect-build/rules_py/releases

uv_bin = use_extension("@rules_py//uv:extensions.bzl", "uv_bin")
uv_bin.toolchain(version = "0.13.4")
use_repo(uv_bin, "uv")

uv = use_extension("@rules_py//uv:extensions.bzl", "uv")
uv.declare_hub(
    hub_name = "pypi",      # Or whatever you wish
)
uv.project(
    hub_name = "pypi",      # Must be a declared hub
    pyproject = "//:pyproject.toml",
    lock = "//:uv.lock",
)

uv.override_package(
    lock = "//:uv.lock",
    name = "cowsay",
    # version = "",    Optional but may be required for disambiguation
    target = "//third_party/py/cowsay:cowsay",
)

# This one hub now has two configurations ("dependency groups") available
use_repo(uv, "pypi")
```

We can configure a default dependency group by setting the `dep_group` flag on
our hub as part of the `.bazelrc`. Each entry in `[dependency-groups]` of the
`pyproject.toml` is registered as a named dependency group. Requirements in
`project.dependencies` remain available in every named group; each dependency
group adds its own requirements to that shared base. Set
`include_project_dependencies = False` on `uv.project()` when named groups
should expose only their own requirements. If no dependency groups are listed,
an implicit default group with the name of the project itself is created.

```
# .bazelrc
common --@pypi//dep_group=dummy
```

Individual targets can request different dependency groups if multiple dependency groups are configured.

```
# BUILD.bazel
load("@rules_py//py:defs.bzl", "py_binary")

py_binary(
   name = "say",
   srcs = ["__main__.py_"],
   deps = ["@pypi//cowsay"],
)

py_binary(
   name = "say_vendored",
   srcs = ["__main__.py_"],
   deps = ["@pypi//cowsay"],
   dep_group = "vendored_say",    # Change the default dep_group choice
)
```

Targets that need every dependency in one dependency group can use the
group-specific lists generated in `defs.bzl`. The `group_deps()` helper follows
the consuming target's `dep_group`, so the group name is never repeated:

```starlark
load("@pypi//:defs.bzl", "group_deps")

py_binary(
    name = "all_vendored",
    dep_group = "vendored_say",
    deps = group_deps(),  # resolves to vendored_say's dependencies
)
```

`group_deps()` returns a `select()` keyed on the active `dep_group`; if no
`dep_group` is set it fails with the list of known groups. It is a function so
future options (such as PEP 508 package extras) can be added as arguments
without breaking callers.

Macros that must inspect membership while loading a BUILD file can use
`group_deps_for(name)`, which returns the membership of one explicit group as
sorted `Label` values and fails if the group is unknown. Read `Label.package`
off the results for normalized names, or pass the labels as `deps` to pin one
group. The aliases still resolve according to the active `dep_group`, so a
target using these labels as `deps` must set the matching group itself. Prefer
`group_deps()` for ordinary rule attributes so the dependency list follows the
consuming target's group automatically.

`all_requirements` (in `requirements.bzl`) remains the hub-wide union for
compatibility with `rules_python`. Under a dependency-group transition, that
union may contain targets which are incompatible with the selected group, so
use the group-specific helpers above when the consuming target sets
`dep_group`. This per-group API has no `rules_python` equivalent, so it lives
in the rules_py native `defs.bzl` rather than the `rules_python`-compatible
`requirements.bzl`.

## The `uv` binary

`uv_bin.toolchain()` fetches the UV binary for the required platform(s) and
publishes `@uv`:

- `@uv//:uv` — host-platform alias for ad-hoc use (`bazel run @uv`,
  `genrule(tools=…)`, `sh_binary(data=…)`).

Optional attributes:

- `name` — hub repo name; defaults to `"uv"` (i.e. `@uv`). Set to a distinct
  value to publish an additional hub (e.g. `@uv_legacy//:uv`) alongside the
  default.
- `version` — defaults to the latest version known to rules_py.
  Unknown versions are still fetchable but non-reproducible unless paired
  with `sha256s`.
- `urls` — mirror templates with `{version}`, `{platform}`, `{ext}`
  placeholders; tried in order. Defaults to the upstream GitHub release URL.
- `sha256s` — map of platform triple to SHA256. Overrides or supplies the
  hashes baked into rules_py. Entries are optional per-platform; a
  platform with an empty-string hash fetches without integrity verification
  and the download is marked non-reproducible (its bytes may vary across
  users).

## Relationship to interpreter provisioning

Unlike `rules_python`, there is no coupling between `uv.project()` and Python
interpreter provisioning. The uv extension only reads lockfiles and generates
build targets — it does not download or configure Python interpreters.

At build time, Bazel's normal toolchain resolution selects an interpreter. You
can provide one via `rules_py`'s own `python_interpreters` extension
(see [interpreter.md](interpreter.md)), via `rules_python`'s
`python.toolchain()`, or any other mechanism that registers a
`@bazel_tools//tools/python:toolchain_type` toolchain. As long as an
appropriate Python toolchain is registered for the target platform, uv targets
will build correctly regardless of how that toolchain was provisioned.

## Example: Doing crossbuilds

The uv machinery honors the `@platforms//cpu` and `@platforms//os` constraint
settings, and will attempt to provide installations of libraries matching the
active constraint set.

In order to cope with various libcs and libc compatibility ranges, rules_py also
provides two Starlark flags

```
--@rules_py//py:platform_libc=glibc
--@rules_py//py:platform_version=2.39
```

The `platform_libc` flag must be the name of a libc (eg. glibc, musl, libsystem,
...) and the `platform_version` flag must be the `major.minor` version of that
libc on the targeted system. This allows for users to specify that they're
crossbuilding from `linux-glibc@2.40` to `linux-musl@1.2` and such.

Crossbuilds can be accomplished simply by setting the `--platform` flag, or
using platform transitions.

```
load("@bazel_lib//lib:transitions.bzl", "platform_transition_filegroup")
load("@rules_py//py:defs.bzl", "py_binary", "py_image_layer")

platform(
    name = "arm64_linux",
    constraint_values = [
        "@platforms//os:linux",
        "@platforms//cpu:aarch64",
    ],
    # These flags must be set to values appropriate for the target. Their
    # default values are appropriate to the host; see "Execution platforms"
    # below for why the host should declare them too.
    flags = [
        "--@rules_py//py:platform_libc=glibc",
        "--@rules_py//py:platform_version=2.39",
    ],
)

py_binary(
    name = "app_bin",
    srcs = ["__main__.py"],
    main = "__main__.py",
    python_version = "3.12",
    dep_group = "psql",
    deps = [
        "@pypi//psycopg2_binary",
    ],
)

# OCI layers containing the binary
py_image_layer(
    name = "app_layers",
    binary = ":app_bin",
)

# The layers reconfigured according to the specified platform
platform_transition_filegroup(
    name = "arm64_layers",
    srcs = [":app_layers"],
    target_platform = ":arm64_linux",
)
```

### Execution platforms in a crossbuild

`platform_libc` and `platform_version` are Starlark flags. When a target
platform sets them, an exec-configured Python tool (`cfg = "exec"`) that
inherits those values while running on a different execution machine resolves
wheels for the wrong platform: a macOS client building for linux/glibc gets
`platform_libc=glibc` in its tools, so neither `macosx_*` wheels (they need
`libsystem`) nor `manylinux_*` wheels (they need `os:linux`) match, and the
package falls back to its sdist. A Linux client targeting a newer glibc is
worse: the tool picks `manylinux` wheels the client cannot load.

On Bazel 9 and later, both flags set `scope = "target"`, so Bazel drops the
target platform's overrides during the exec transition. Local exec tools
automatically fall back to the host-probed defaults without configuring
`--host_platform`, while explicit `flags` on `--host_platform` or
`--extra_execution_platforms` still take precedence.

Bazel 8 ignores `scope = "target"` and carries Starlark flags unchanged into
exec configurations. rules_py resets both flags to the host's values for the
frontend of every native sdist build (the `pep517_frontend` wrapper), but pure
sdist frontends and user-defined exec tools (such as a `py_binary` behind a
`cfg = "exec"` attribute) do not get that reset automatically.

To fix local crossbuilds on Bazel 8 across macOS, Linux, and Windows, point
`--host_platform` at `@rules_py//py:host_platform`:

```
# .bazelrc
common --host_platform=@rules_py//py:host_platform
```

`@rules_py//py:host_platform` inherits from `@platforms//host` and declares
`platform_libc` and `platform_version` with the values probed from the build
host. Because a platform's `flags` are merged into every configuration that
selects it through `--platforms`, and the exec transition sets `--platforms`
to the chosen execution platform after any Starlark transition has run, the
execution platform's values win for user tools and generated frontends alike.

Note the compatibility and cache tradeoff: when `--platforms` is not set,
`--host_platform` is also the target platform, so each machine's probed OS/libc
version applies to local builds (just as the default `platform_libc` and
`platform_version` values do without `--host_platform`) and overrides those
flags on the command line. Output paths and actions stay identical for targets
that resolve the same wheel across OS versions, but machines on different OS
versions can select different native wheels (for example `manylinux_2_28` vs
`manylinux_2_38`) and miss remote cache on those packages. If you want a
uniform compatibility floor and identical wheel selection across developer
machines and CI, declare fixed per-OS host platforms instead and select them
with a platform-specific config:

```starlark
platform(
    name = "host_macos",
    parents = ["@platforms//host"],
    flags = [
        "--@rules_py//py:platform_libc=libsystem",
        "--@rules_py//py:platform_version=14.0",
    ],
)

platform(
    name = "host_linux",
    parents = ["@platforms//host"],
    flags = [
        "--@rules_py//py:platform_libc=glibc",
        "--@rules_py//py:platform_version=2.35",
    ],
)
```

```
# .bazelrc
common --enable_platform_specific_config
build:macos --host_platform=//platforms:host_macos
build:linux --host_platform=//platforms:host_linux
```

Use the lowest libc version your machines of that OS run: `platform_version` is
a compatibility floor, and a tool resolved for a newer version than the machine
has will not load. The host platform is also the target platform of any build
that does not set `--platforms`, so these `flags` apply to local builds that
are not crossbuilds too, and they take precedence over the same flags given on
the command line. A platform's `flags` cannot use `select()`, which is why a
single checked-in host platform only works when every machine runs the same OS.

The same declaration belongs on any platform registered with
`--extra_execution_platforms`, such as a remote execution pool. On Bazel 9+,
this is a behavior change for pools without `flags`: a macOS client building for
a Linux target on a Linux RBE pool without `flags` previously worked by accident
because exec tools inherited `glibc` from the target platform, whereas with
`scope = "target"` those tools now fall back to the client's `libsystem` on the
Linux worker. Declare `platform_libc` and `platform_version` on every remote
execution platform so exec tools match the worker regardless of client OS or
Bazel version.

## Example: Constraining library compatibility

By default uv hubs let you write `py_library` and other targets which are
compatible with _any_ dependency group providing all the needed requirements.

But sometimes you want a library to be incompatible with a dependency group;
either because it depends on packages at versions below what are available in
that dependency group or as part of an internal migration or for some other reason.

As a facility each hub's `@<hub>//:defs.bzl` provides a pair of helper macros
for generating appropriate `target_compatible_with` logics. These helpers return
case dicts which may either be manipulated or `select()`ed on.
Under `compatible_with()`, a target is incompatible with a dep_group that only
other hubs define, but analysis fails for a dep_group that no hub defines, so a
typo is not silently skipped.

```
load("@pypi//:defs.bzl", "compatible_with", "incompatible_with")

py_library(
  name = "requires_prod",
  srcs = ["foo.py"],
  deps = ["@pypi//cowsay"],
  # Allowlist
  target_compatible_with = select(compatible_with(["prod"])),
)

py_library(
  name = "not_in_prod",
  srcs = ["foo.py"],
  deps = ["@pypi//cowsay"],
  # Allowlist
  target_compatible_with = select(incompatible_with(["prod"])),
)
```

## A mental model

```
@pypi                                     # Your UV built hub repository
@pypi//requests:requests                  # The library for a requirement
@pypi//jinja2-cli/entrypoints:jinja2-cli  # A requirement's declared entrypoint
```

This central hub wraps "spoke" internal dependency group repos. For instance if you have two
dependency groups "a" and "b", then each hub target for a requirement is a `select()` alias
over the dependency group targets in which that requirement is defined.

Hub requirement targets are _incompatible_ with dependency group configurations in which the
requirement in question is not defined.

### Conditional dependencies and the empty target

When a package is gated entirely behind an environment marker (e.g.
`iniconfig; sys_platform == 'win32'`), the hub generates a `select()` alias
with one arm per marker expression plus a `//conditions:default` arm that
resolves to an internal empty `py_library`. This makes the `select()` total on
all platforms: on non-Windows hosts the alias selects the empty library, which
contributes no sources and no transitive deps, rather than failing analysis.

If you inspect the generated BUILD files under the hub repository you will see
targets named `empty` and `empty_whl` — these are intentional stubs and not a
sign of a missing dependency.

Each dependency group requirement is backed by a `whl_install` rule which chooses among
prebuilt wheels listed in the lockfile to produce the equivalent of a
`py_library`.

An sdist (if available) will be built into a wheel for installation if no wheels
are available, or no wheels matching the target configuration are found. Sdist
builds occur using the configured Python and Cc toolchains.

### Marker version precision

Markers evaluate `python_version` and `python_full_version` from the configured
version flags: `--@rules_py//py:python_version` when set, otherwise the
rules_python `python_version` flag. Comparison happens at the precision the
flag provides — a bare `3.12` evaluates `python_full_version` as `3.12.0`,
regardless of the patch version the provisioned interpreter ships. Patch-precise
markers such as `python_full_version < '3.12.4'` require a full
`major.minor.patch` flag value to evaluate correctly.

### Declaring source-built console scripts

Downloaded wheels expose their console scripts while repositories are
generated. For source-built wheels, the default configure tool reads the
distribution-owned `*.egg-info/entry_points.txt` in the sdist and forwards its
console scripts to venv assembly. If an sdist has no usable entry-point
metadata, declare the complete script map on that package's override:

```starlark
uv.override_package(
    lock = "//:uv.lock",
    name = "example-package",
    console_scripts = {
        "example": "example_package.cli:main",
    },
)
```

The optional `version` on `override_package` follows the existing override
rules: omit it when the lock resolves one version of the package. The
declaration takes precedence over detected scripts and is attached only to the
source-build select arm. If a prebuilt wheel is selected instead, its inspected
metadata remains authoritative. The package layout remains unknown at analysis
time, so the complete source-built wheel still participates in the normal
`.pth` fallback.

An explicit `console_scripts = {}` suppresses all detected scripts, which is
useful when a pre-build patch removes stale entry-point metadata.

### Build-time toolchains

A native sdist build may need tools beyond the C++ toolchain: a JDK for JNI
extensions, Ant, cargo and rustc for Rust extensions. Tools one package needs
go on that package's override and their well-known make-variables reach the
build environment on their own:

```starlark
uv.override_package(
    name = "jpype1",
    lock = "//:uv.lock",
    toolchains = ["@bazel_tools//tools/jdk:current_java_runtime"],
)
```

Toolchain files become inputs of that package's build action and of no
other, which is what keeps a JDK out of every unrelated sdist build. Rust is
the exception with its own declaration below: rules_py detects which sdists
build Rust, so one module-wide declaration is precise.

`$(JAVA)` and `$(JAVABASE)` arrive as `JAVA` and `JAVA_HOME`; `$(ANT_HOME)` and
`$(ANT_BIN_DIR)` likewise; `$(CARGO)`, `$(RUSTC)`, `$(RUST_SYSROOT)` and
`$(RUST_HOST_SYSROOT)` as the variables the Rust build path reads, for
toolchains wired by hand. Any other make-variable a toolchain exports still
needs an explicit `env` entry (`"FOO": "$(FOO)"`), and an explicit entry always
wins over the derived value.

Rust sdists (maturin, setuptools-rust) build with the Rust toolchain your
module registers. Fetching rustc and cargo is the Rust rulesets' job, and
rules_py depends on neither of them, so point `uv.rust_toolchain()` at the
toolchain once and every Rust sdist of every `uv.project()` in the module is
wired to it. Either ruleset works:

- [rules_rust](https://github.com/bazelbuild/rules_rust):
  `toolchain = "@rules_rust//rust/toolchain:current_rust_toolchain"`
- [rules_rs](https://github.com/hermeticbuild/rules_rs): expose the `rules_rust`
  repository it fetches and point at its `current_rust_toolchain`:

  ```starlark
  rules_rust_rs = use_extension("@rules_rs//rs:rules_rust.bzl", "rules_rust")
  use_repo(rules_rust_rs, rules_rust_rs = "rules_rust")
  ```

  then `toolchain = "@rules_rust_rs//rust/toolchain:current_rust_toolchain"`.
- A consumer-defined `alias()` or wrapper exposing rules_rust's toolchain
  providers: pass `toolchain_type` alongside `toolchain` (for example
  `toolchain_type = "@rules_rust//rust:toolchain_type"`), because the ruleset's
  toolchain type cannot be inferred from an alias in another package or
  repository.

Scope a declaration with `lock` to the project's `uv.lock`; every Rust sdist
of that project builds with it, and no other package is touched:

```starlark
uv.rust_toolchain(
    lock = "//my_project:uv.lock",
    toolchain = "@rules_rust//rust/toolchain:current_rust_toolchain",
)
```

A declaration without `lock` covers every `uv.project()` of the module that
no scoped declaration covers — the right shape for a module building
everything on one toolchain. Mixed workspaces declare one per project; a
scoped declaration wins over the module-wide one for its project:

```starlark
uv.rust_toolchain(
    lock = "//other:uv.lock",
    toolchain = "@rules_rust_rs//rust/toolchain:current_rust_toolchain",
)
```

Every sdist whose build backend is maturin, or whose build requirements
include setuptools-rust, then gets the Rust toolchain resolved inside the
wheel action's execution group (`TARGET_EXEC_GROUP`): `cargo`, `rustc`, and
the target standard library come from the group's resolved Rust toolchain,
and the execution platform's standard library (for `build.rs` scripts and
proc-macro crates in cross builds) resolves against that same execution
platform via `config.exec(exec_group = ...)`. No `uv.override_package` entry
is needed for Rust packages; passing conflicting Rust toolchain variables in
`uv.override_package(toolchains = ...)` or `env` while `uv.rust_toolchain()`
is active fails explicitly, and a Rust sdist in a module with no
`uv.rust_toolchain()` covering its project fails while the repository is
generated, naming the declaration to add. Only declared Rust builds count:
an sdist that merely ships `.rs` files (zstandard's optional extension) gets
no Rust wiring and builds as before. The crates the
sdist's workspace-root `Cargo.lock` pins on crates.io are fetched with their
checksums while the repository is generated and vendored into it; cargo then
builds offline, so the build needs no network and works under remote execution.
Reproducibility is same-host across sandboxes (execroot paths are remapped and
Cargo's `-C metadata` is preserved verbatim); symbol hash differences across
distinct host triples are an upstream Cargo limitation. A lock that
pins crates outside crates.io (git or path sources) is rejected. An sdist
without a `Cargo.lock` builds with network access and a warning naming the
`:cargo_lock` target of its generated repository. `bazel run` that target
and it resolves the crates with the project's own Rust toolchain and writes
the lock into the workspace:

```
bazel run @sdist_build__my_project__tiktoken__0_13_0//:cargo_lock -- third_party/tiktoken.Cargo.lock
```

The repository is `sdist_build__<project>__<package>__<version>`, with the
project's `pyproject.toml` name; the warning prints it in canonical form,
so either add it to `use_repo` or spell it with `@@` as printed. The argument
is the workspace-relative output, `<name>-<version>.Cargo.lock` at the root
when omitted. Declare the file with
`uv.override_package(cargo_lock = "//third_party:tiktoken.Cargo.lock")` and
it is vendored and placed next to the sdist's `Cargo.toml` before the build;
once declared, the target regenerates that file in place. maturin is told
not to download a Rust toolchain of its own (`MATURIN_NO_INSTALL_RUST=1`): a
Rust sdist with no toolchain wired fails instead of fetching rustc inside the
build.

The rustc cargo runs is a wrapper that also makes the extension independent
of where the action ran: sandbox and execroot paths are remapped out of the
binaries (`--remap-path-prefix`), target crates compile as one codegen unit,
and the `-C metadata=` hash cargo mangles into every symbol — which mixes in
the host line of `rustc -vV`, so two executor platforms produce different
wheels — is replaced for target crates by one derived from the toolchain's
release string and the crate's own identity (package name and version, crate
name, manifest content, types, cfgs, target and the codegen options its
profile sets). The wheel's bytes then match across hosts
and downstream actions hit the cache. Crates that compile C or C++ through
cc-rs (`ring`, `zstd-sys`) find the wired C toolchain under `CC_<triple>`,
`CXX_<triple>`, `AR_<triple>` and `RANLIB_<triple>` instead of whatever is on
the PATH.

PyO3 needs no configuration file from rules_py: in a cross build maturin
writes its own `PYO3_CONFIG_FILE` from the `--interpreter` it is handed, and
setuptools-rust builds derive pointer width and ABI from
`PYO3_CROSS_PYTHON_VERSION` and the target triple, which the helper sets. A
PyO3 release older than the Python it is built for refuses to compile and
names `PYO3_USE_STABLE_ABI_FORWARD_COMPATIBILITY=1` as the way to build
against the stable ABI anyway; pass it through
`uv.override_package(env = {...})` for that package rather than globally,
since it changes the wheel's ABI tag.

### Backend config settings

PEP 517 backends take a free-form `config_settings` dictionary. Declare it
per package on the override and it reaches the backend unchanged, for pure and
native source builds alike:

```starlark
uv.override_package(
    lock = "//:uv.lock",
    name = "numpy",
    config_settings = {
        "setup-args": [
            "-Dblas=none",
            "-Dlapack=none",
        ],
    },
)
```

Each key maps to a list of values: a single value reaches the backend as a
string, several as a list. The keys and their meaning belong to the package's
build backend, so look them up in its documentation: `setup-args` for
meson-python, `cmake.define.<VAR>` or `cmake.args` for scikit-build-core,
`--build-option` for setuptools. A sdist has exactly one build backend, so the
settings have exactly one recipient. If a project's README shows
`pip install --config-settings key=value` or `python -m build -C key=value`,
the same `key` and `value` go here. Packages
that fall back to `setup.py bdist_wheel` (a `pyproject.toml` without the
dynamic metadata setuptools still reads from `setup.py`) cannot take config
settings and fail the build with an explicit error.

## Best practices

**Consolidate your hubs**. In `rules_python`, environments with multiple depsets
needed to make multiple `pip.parse()` calls each of which created a hub. This
created the problem of transitive depset inconsistency (this target uses deps
from this hub but depends on a library that uses deps from elsewhere).

By using single hub throughout your repository and leaning on dependency group configuration
to choose the right one at the right point in time, your dependency management
gets a lot easier and your builds become internally consistent.

**Only use one hub**. The hub name is configurable in order to accommodate
whatever your existing `pip.parse` may be called, but there's no reason to use
more than one hub within a single repository. Each dependency set should be
registered as a separate dependency group within the same hub.

**Enable the repository contents cache**. Every wheel `uv` locks gets its own
repository, and fetching one extracts the wheel's metadata. These repository
rules are reproducible, so Bazel's repository contents cache can reuse their
results across output bases, worktrees and `bazel clean --expunge`:

```
# .bazelrc
common --repo_contents_cache=~/.cache/bazel-repo-contents
```

## Gazelle integration

If you use [Gazelle](https://github.com/bazelbuild/bazel-gazelle) with the
[aspect-gazelle](https://github.com/aspect-build/aspect-gazelle) Python
extension, you need a `gazelle_python.yaml` manifest that maps Python import
names to their PyPI package names. The `gazelle_python_manifest` rule generates
this file from your locked wheels.

```starlark
# BUILD.bazel (typically at the workspace root)
load("@rules_py//uv:defs.bzl", "gazelle_python_manifest")

gazelle_python_manifest(
    name = "gazelle_python_manifest",
    hub = "pypi",
    include_stub_packages = True,
    venvs = ["default"],
)
```

**Parameters:**

- `hub` — The name of your uv hub (must match `uv.declare_hub(hub_name = ...)`).
- `include_stub_packages` — Whether to index conventional stub distributions such as
  `types-requests` and `asyncpg-stubs`. The Gazelle Python extension then adds matching
  stub dependencies automatically. Defaults to `False`.
- `platform_parent` — Parent platform for the synthetic platforms this rule uses to pin
  each venv's dependency group. Defaults to `@platforms//host`, which carries only bare
  OS and CPU constraints. Set it when that isn't enough: pass your custom `--host_platform`
  when hermetic C++ toolchains gate on extra constraints, so sdist builds in the hub can
  still resolve a cc toolchain; or pass the target platform when cross-compiling, so wheel
  selection follows it instead of snapping back to the host. In the cross-compilation case,
  `bazel run <name>.update` builds any package that has no wheel at all *for that platform* —
  that needs an execution platform able to run those builds (e.g. remote execution). A
  package with wheels, but none for that platform, is indexed from one of its other wheels
  instead.
- `venvs` — List of dependency group names whose wheels should be indexed. Module mappings
  from all listed dependency groups are merged into a single manifest.

This creates two targets:

- `:gazelle_python_manifest` — builds the manifest YAML
- `:gazelle_python_manifest.update` — copies the built manifest into your source tree

To generate or refresh the manifest:

```shell
bazel run //:gazelle_python_manifest.update
```

This writes `gazelle_python.yaml` next to the BUILD file. Commit it to your
repository so that Gazelle can resolve Python imports without rebuilding the
manifest on every invocation.

If you have multiple dependency groups with different dependency sets, list them all to
produce a complete mapping:

```starlark
gazelle_python_manifest(
    name = "gazelle_python_manifest",
    hub = "pypi",
    venvs = ["web", "ml", "cli"],
)
```

## Troubleshooting

### Verbose logging for uv repository rules

To diagnose issues with source distribution (sdist) builds or git archive fetching,
set the `RULES_PY_UV_VERBOSE` environment variable to any non-empty value:

```bash
bazel build --repo_env=RULES_PY_UV_VERBOSE=1 //...
```

You can also set it in your `.bazelrc` to apply to all builds:

```
# .bazelrc
common --repo_env=RULES_PY_UV_VERBOSE=1
```

When enabled, `rules_py` prints additional diagnostic information during
repository rule execution, including:

- **Sdist inspection failures** — output from the sdist configure tool when it fails.
- **Missing archives** — warnings when an archive path cannot be resolved from a source label.
- **Native source detection** — confirmation when native (non-Python) sources are detected in an sdist.
- **Pure-Python fallback** — warnings when an sdist cannot be inspected and a pure-Python build is assumed.
- **Bootstrap-cycle omissions** — warnings when the package being built is dropped from its build requirements' runtime dependencies.
- **Git archive commands** — the exact `git` command executed and its stdout/stderr.
- **Package version overrides** — confirmation when a package version is overridden with a local target.

## Differences and Gotchas

**Lock your build tools**. In order to perform sdist builds and support
libraries which are packaged only as sdists (which is more common than you'd
think) uv needs a Python build tool to use. Uv currently uses `setuptools` and
`build`, both of which must be installed in your lock solution. You may
encounter configuration errors if these tools would be required and are not
available.

**No default dependency group?** In order to implement the `dep_group=` transition on `py_binary`
et. all, the `dep_group` flag has to be statically known. This means we get one global
"current dependency group" flag, no matter how many hubs you have.

It only really makes sense to use the `--@pypi//dep_group=default` flag as part of
your `.bazelrc`, because then the scope of where that default is applied is well
bounded to your repository with your hub.

We could allow the `_main` repository to set a default dependency group name, but the
semantics are weird if the `_main` repository defines more than one hub. Which
is poor practice but possible. So rather than have weird behavior we don't
support this.

**What's with annotations?** The `uv.lock` format is great, but it's missing
some key information. Such as what requirements apply when performing sdist
builds. Annotations are the current workaround for how to associate such
required but nonstandardized and missing dependency data with requirements.
Set `native = true|false` on a package annotation to override automatic sdist
native detection and select the native or pure-Python wheel build path.

**Why aren't entrypoints automatically created?** Downloaded-wheel entrypoints
and distribution-owned sdist egg-info entrypoints are discovered while
repositories are generated. For sdists without entry-point metadata, declare
console scripts with `uv.override_package(console_scripts = {...})`.

If you need a given entrypoint as a Bazel target, it needs to be manually
declared. In most cases of normal entrypoints this is quite easy. Tools like
`ruff` which distribute binaries as "wheels" are tricky and not yet supported.

**Which wheel data files reach `sys.prefix`?** A wheel may ship files under the
PEP 427 `<name>-<version>.data/data/` scheme, which pip installs into the
environment prefix — this is how Jupyter extensions land in
`sys.prefix/share/jupyter`, for example. `py_venv` resolves ownership of these
per file, so several wheels contributing to one directory (`share/jupyter/`)
union rather than shadow each other. When two wheels claim the identical path,
the last one wins, matching pip's overwrite behaviour, and the conflict is
reported under the target's `package_collisions` policy (`warning` by default).

What the venv materialises is the coarsest set of symlinks preserving that
resolution: a directory one wheel owns outright is bound whole, and assembly
descends only where wheels share one. `share/jupyter/labextensions` becomes a
single symlink; `share/jupyter/` itself stays a real directory with one entry
per contributor. Binding a directory exposes everything the owning wheel
installed beneath it, so the wheel's path set must be complete — for uv-managed
wheels `RECORD` is that set, and the install action verifies the tree matches
it.

Data files under `bin/`, `lib/`, and `pyvenv.cfg` are **not** projected, and are
likewise reported under `package_collisions`. Those prefix roots hold artifacts
the venv generates itself — the interpreter symlinks, `activate`,
console-script wrappers, `site-packages` and its merged package trees — and a
wheel-owned file landing on one of those names is a Bazel action conflict,
which fails analysis before any `package_collisions` policy can apply. The whole
root is reserved rather than just the generated names: which names exist depends
on the venv's interpreter version and console-script resolution, so a per-name
rule would make the same wheel project or drop depending on which binary
consumed it. This is stricter than pip, which would install e.g.
`.data/data/lib/pkgconfig/foo.pc` or `.data/data/bin/helper`. The files still
exist in the wheel's install tree; reach them with a
`filegroup(output_group = "install_dir")` on the wheel target if you need them.

The PEP 427 `scripts` and `headers` categories are not projected into the venv
at all.

**Source-built wheels project no data files.** When a package resolves to an
sdist — no compatible wheel exists, or `no-binary-package` forces a source build
— its contents are unknowable while repositories are generated, so no layout
metadata is published for it. Imports still work through the `.pth` fallback and
console scripts are recovered from the sdist's entry-point metadata, but a data
file has neither: `sys.prefix` has no `addsitedir` analogue, and a wheel's data
paths cannot be known without building it. The files are unpacked into the
wheel's install tree and reachable through
`filegroup(output_group = "install_dir")`, but nothing appears under
`sys.prefix`. Prefer a prebuilt wheel for packages whose resources are
discovered that way.

## Acknowledgements

- Jeremy Volkman's `rules_pycross` is in a direct precursor and inspiration for
  this tool. They use the same strategy, uv is just able to leverage an off the
  shelf lockfile format which postdates Jeremy's efforts.

- Richard Levasseur and Ignas Anikevicius of `rules_python` have been great
  collaborators and good sports in my treating the `rules_python` authors
  meeting as the bazel-python-sig. Ignas in particular created the marker
  evaluation code which makes uv's conditional dependency activation possible,
  and Richard provided the example for programmable constraints with flags.

This work was made possible by support from Physical Intelligence, the RAI
Institute and others to whom we're grateful.
