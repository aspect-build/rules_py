"""Compile Python sources into PEP 552 hash-based bytecode.

Usage: pyc_compile.py --invalidation-mode MODE --expect-version VERSION SRC DFILE OUT...
       pyc_compile.py --invalidation-mode MODE --expect-version VERSION --manifest FILE

MODE is `checked-hash` or `unchecked-hash`. VERSION is the target runtime's
`MAJOR.MINOR`, or its full version for a prerelease; the compiler refuses to
emit bytecode the target runtime would reject. DFILE is the source path stored
in the code objects. In single-source mode, each OUT gets the same bytecode.
A manifest holds SRC, DFILE and OUT of each source, one per line, so one
process compiles many sources.
"""

import argparse
import importlib.util
import marshal
import sys
import traceback

_PRERELEASE_ABBREVS = {"alpha": "a", "beta": "b", "candidate": "rc"}

_FLAGS = {"unchecked-hash": 0b01, "checked-hash": 0b11}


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


def compile_source(src: str, dfile: str, mode: str) -> bytes:
    with open(src, "rb") as f:
        source = f.read()
    try:
        code = compile(source, dfile, "exec", dont_inherit=True, optimize=0)
    except SyntaxError as exc:
        sys.exit("".join(traceback.format_exception_only(type(exc), exc)).rstrip())
    return b"".join(
        [
            importlib.util.MAGIC_NUMBER,
            _FLAGS[mode].to_bytes(4, "little"),
            importlib.util.source_hash(source),
            marshal.dumps(code),
        ]
    )


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--invalidation-mode", choices=sorted(_FLAGS), required=True)
    parser.add_argument("--expect-version", required=True)
    parser.add_argument("--manifest")
    parser.add_argument("files", nargs="*")
    args = parser.parse_args()
    if args.manifest:
        if args.files:
            parser.error("positional paths cannot be combined with --manifest")
        with open(args.manifest) as f:
            files = f.read().splitlines()
        if not files or len(files) % 3:
            parser.error("expected SRC DFILE OUT triples, got {} paths".format(len(files)))
        check_version(args.expect_version)
        for i in range(0, len(files), 3):
            src, dfile, out = files[i : i + 3]
            data = compile_source(src, dfile, args.invalidation_mode)
            with open(out, "wb") as f:
                f.write(data)
        return
    if len(args.files) < 3:
        parser.error("expected SRC DFILE OUT..., got {} paths".format(len(args.files)))
    src, dfile, *outs = args.files
    check_version(args.expect_version)
    data = compile_source(src, dfile, args.invalidation_mode)
    for out in outs:
        with open(out, "wb") as f:
            f.write(data)


if __name__ == "__main__":
    main()
