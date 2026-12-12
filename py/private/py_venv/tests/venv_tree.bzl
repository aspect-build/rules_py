"""Snapshot rule that dumps the full venv tree structure for review diffs.

Produces a deterministic text file listing every symlink (with target)
and text file (with content, unless it is large) inside a ``py_venv`` target's output tree.
Used via ``write_source_files`` so changes to the venv assembly surface
as a reviewable diff.

The venv is transitioned to a fixed platform (``platform``) so interpreter
repo names and pyvenv.cfg contents are identical on every host, and to the
default physical layout so the snapshot ignores
``--//py:experimental_indexed_imports``.
"""

load("//py/private/py_venv:defs.bzl", "VirtualenvInfo")

_INDEXED_IMPORTS_FLAG = "//py:experimental_indexed_imports"

def _snapshot_platform_transition_impl(_settings, attr):
    return {
        "//command_line_option:platforms": str(attr.platform),
        _INDEXED_IMPORTS_FLAG: False,
    }

_snapshot_platform_transition = transition(
    implementation = _snapshot_platform_transition_impl,
    inputs = [],
    outputs = [
        "//command_line_option:platforms",
        _INDEXED_IMPORTS_FLAG,
    ],
)

def _venv_tree_impl(ctx):
    output = ctx.actions.declare_file(ctx.label.name + ".snap")
    venv = ctx.attr.venv[0]
    bin_python = venv[VirtualenvInfo].bin_python
    ctx.actions.run_shell(
        inputs = venv[VirtualenvInfo].runtime_files if ctx.attr.runtime else venv[DefaultInfo].default_runfiles.files,
        outputs = [output],
        arguments = [output.path, bin_python.path],
        command = r"""
            set -e
            OUT="$(pwd)/$1"
            BIN_PYTHON="$2"
            ROOT="$(dirname "$(dirname "$BIN_PYTHON")")"
            cd "$ROOT"
            {
                find . | sort | while read p; do
                    if [ -L "$p" ]; then
                        target=$(readlink "$p")
                        case "$target" in
                            /*)
                                if [ -f "$p" ] && [ "$(wc -c < "$p")" -lt 8192 ]; then
                                    echo "FILE ${p#./}"
                                    echo "---"
                                    cat "$p"
                                    echo "---"
                                elif [ -f "$p" ]; then
                                    echo "FILE ${p#./} (large)"
                                fi
                                ;;
                            *)
                                echo "LINK ${p#./} -> $target"
                                ;;
                        esac
                    elif [ -f "$p" ] && [ "$(wc -c < "$p")" -lt 8192 ]; then
                        echo "FILE ${p#./}"
                        echo "---"
                        cat "$p"
                        echo "---"
                    elif [ -f "$p" ]; then
                        echo "FILE ${p#./} (large)"
                    fi
                done
            } > "$OUT"
        """,
    )
    return DefaultInfo(files = depset([output]))

venv_tree = rule(
    implementation = _venv_tree_impl,
    attrs = {
        "venv": attr.label(
            providers = [VirtualenvInfo],
            mandatory = True,
            cfg = _snapshot_platform_transition,
            doc = "A `py_venv` target whose venv tree to snapshot.",
        ),
        "platform": attr.label(
            default = "//py/private/py_venv/tests:snapshot_platform",
            doc = "The platform to assemble the venv for.",
        ),
        "runtime": attr.bool(
            doc = "Snapshot what a consuming launcher sees (`VirtualenvInfo.runtime_files`) instead of the venv's own runfiles.",
        ),
        "_allowlist_function_transition": attr.label(
            default = "@bazel_tools//tools/allowlists/function_transition_allowlist",
        ),
    },
)
