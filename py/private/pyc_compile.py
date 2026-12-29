"""Compile one Python source into PEP 552 hash-based bytecode.

Usage: pyc_compile.py --invalidation-mode MODE --expect-version VERSION SRC DFILE OUT
       pyc_compile.py --invalidation-mode MODE --expect-version VERSION --manifest FILE
       pyc_compile.py --invalidation-mode MODE --expect-version VERSION --stdlib DIR [--exclude GLOB]...

MODE is `checked-hash` or `unchecked-hash`. VERSION is the target runtime's
`MAJOR.MINOR`, or its full version for a prerelease; the compiler refuses to
emit bytecode the target runtime would reject. DFILE is the source path stored
in the code objects. A manifest holds SRC, DFILE and OUT of each source, one
per line, so one process compiles many sources. `--stdlib` replaces the
bytecode of a standard library in place, each `.pyc` where CPython looks it up,
except for test suites, `site-packages` and paths a GLOB matches. Its DFILE is
the source path below the working directory, with `/` on every host.
"""

import argparse
import fnmatch
import importlib.util
import marshal
import pathlib
import shutil
import sys
import traceback
import types

_PRERELEASE_ABBREVS = {"alpha": "a", "beta": "b", "candidate": "rc"}

_FLAGS = {"unchecked-hash": 0b01, "checked-hash": 0b11}

_UNCOMPILED_DIRS = {"site-packages", "test", "tests"}


def running_version() -> str:
    major, minor, micro, level, serial = sys.version_info
    if level == "final":
        return "{}.{}".format(major, minor)
    return "{}.{}.{}{}{}".format(major, minor, micro, _PRERELEASE_ABBREVS.get(level, level), serial)


def check_version(expected: str) -> None:
    actual = running_version()
    if actual != expected:
        sys.exit(
            "pyc compiler is Python {}, the target runtime is {}: its bytecode "
            "would not load there".format(actual, expected)
        )


def references(value: object) -> "list[object]":
    """`value` and every object marshal writes for it, each referenced by the list."""
    found = [value]
    if isinstance(value, types.CodeType):
        children = [
            value.co_consts,
            value.co_names,
            value.co_varnames,
            value.co_freevars,
            value.co_cellvars,
            value.co_filename,
            value.co_name,
            getattr(value, "co_qualname", None),
        ]
    elif isinstance(value, (tuple, frozenset)):
        children = list(value)
    elif isinstance(value, slice):
        children = [value.start, value.stop, value.step]
    else:
        children = []
    for child in children:
        found += references(child)
    return found


def compile_source(src: str, dfile: str, mode: str) -> bytes:
    with open(src, "rb") as f:
        source = f.read()
    try:
        code = compile(source, dfile, "exec", dont_inherit=True, optimize=0)
    except SyntaxError as exc:
        sys.exit("".join(traceback.format_exception_only(type(exc), exc)).rstrip())
    # marshal marks an object as shared when anything else refers to it, such as
    # a name that a module loaded here also uses, and the loaded modules differ
    # between hosts. So keep another reference to every object.
    held = references(code)
    data = marshal.dumps(code)
    del held
    return b"".join(
        [
            importlib.util.MAGIC_NUMBER,
            _FLAGS[mode].to_bytes(4, "little"),
            importlib.util.source_hash(source),
            data,
        ]
    )


def compile_stdlib(stdlib: str, excludes: "list[str]", mode: str) -> None:
    for cache in list(pathlib.Path(stdlib).rglob("__pycache__")):
        shutil.rmtree(cache)
    for source in sorted(path.as_posix() for path in pathlib.Path(stdlib).rglob("*.py")):
        if not _UNCOMPILED_DIRS.isdisjoint(source.split("/")):
            continue
        if any(fnmatch.fnmatchcase(source, pattern) for pattern in excludes):
            continue
        out = pathlib.Path(importlib.util.cache_from_source(source))
        out.parent.mkdir(exist_ok=True)
        out.write_bytes(compile_source(source, source, mode))


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--invalidation-mode", choices=sorted(_FLAGS), required=True)
    parser.add_argument("--expect-version", required=True)
    parser.add_argument("--manifest")
    parser.add_argument("--stdlib")
    parser.add_argument("--exclude", action="append", default=[])
    parser.add_argument("files", nargs="*")
    args = parser.parse_args()
    if args.stdlib:
        check_version(args.expect_version)
        compile_stdlib(args.stdlib, args.exclude, args.invalidation_mode)
        return
    if args.manifest:
        with open(args.manifest) as f:
            files = f.read().splitlines()
    else:
        files = args.files
    if not files or len(files) % 3:
        parser.error("expected SRC DFILE OUT triples, got {} paths".format(len(files)))
    check_version(args.expect_version)
    for i in range(0, len(files), 3):
        src, dfile, out = files[i : i + 3]
        data = compile_source(src, dfile, args.invalidation_mode)
        with open(out, "wb") as f:
            f.write(data)


if __name__ == "__main__":
    main()
