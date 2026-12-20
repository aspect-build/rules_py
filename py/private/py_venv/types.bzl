"""quasi-public types."""

# py_venv rule kinds that carry PY_TOOLCHAIN. Reading
# `ctx.rule.toolchains[PY_TOOLCHAIN]` at these nodes yields the interpreter
# resolved under the consumer's Python version transition.
PY_VENV_KINDS = ("py_venv", "_py_venv", "_py_venv_lib")

def venv_root(bin_python):
    """The venv root's runfiles-relative rootpath, derived from the
    `bin/python` symlink's short_path (drop the trailing `bin/python`).
    The value `py_venv` and its launcher export as `VIRTUAL_ENV`."""
    return bin_python.short_path.rsplit("/", 2)[0]

VirtualenvInfo = provider(
    doc = """Provider emitted by `py_venv` identifying a materialised
virtualenv for downstream consumers.

Consumed by `py_binary` / `py_test` when `expose_venv = True` splits
the call into a sibling py_venv + a binary that consumes it. The
binary's launcher exec's the venv's `bin_python`.
""",
    fields = {
        "bin_python": "File — the venv's bin/python symlink. Callers needing a launcher target point here.",
        "imports": "depset[str] — rlocation-root-relative import paths covered by this venv. Mirrors `PyInfo.imports` of the venv's dep closure.",
        "pyi_imports": "depset[str] — import roots of `type_deps` in the transitive closure, for type checkers only. Surfaced by py_binary as `PyInfo.pyi_imports`.",
        "runtime_runfiles": "Runfiles — venv, wheels, and data without Python import sources.",
        "sourceless_runtime_runfiles": "Runfiles — `runtime_runfiles` with the Python modules the venv generates for itself as their colocated bytecode, for a `sourceless` launcher.",
        "transitive_pyi_files": "depset[File] — `.pyi` type stubs from `srcs`, `deps` and virtual-resolution targets, plus the full source and stub closure of `type_deps`. Surfaced by py_binary as `PyInfo.transitive_pyi_files`; never placed in runfiles.",
        "transitive_sources": "depset[File] — source artifacts carried by this venv: its own `srcs`, sources from `deps` that emit `PyInfo`, and files contributed by virtual-resolution targets. Surfaced by py_binary as `PyInfo.transitive_sources` so downstream consumers see the same source closure they'd see if srcs/deps lived on the binary directly.",
        "runtime_files": "depset[File] — generated venv support files and the runfiles library, without `modules`; excludes dependency and interpreter runfiles.",
        "modules": "depset[File] — the Python modules the venv generates for itself, such as the import index's.",
        "sourceless_modules": "depset[File] — what replaces `modules` under `sourceless`: their colocated bytecode, or the source nothing compiled.",
        "console_scripts": "depset[File] — `bin/<name>` console-script wrappers and, on runnable venvs, `bin/activate`. Not part of `runtime_runfiles`; launchers add them via `include_console_scripts`.",
    },
)
