"""Fail unless every bytecode file carries a PEP 552 checked-hash header.

Usage: pyc_check.py @ARGFILE, whose lines are STAMP and then each PYC.

Writes STAMP when every PYC is checked-hash, so bytecode another ruleset
produced can join a `--@rules_py//py:pyc_invalidation_mode=checked-hash`
build only when the runtime will validate it against its source.
"""

import sys

CHECKED_HASH = 0b11


def unchecked(paths: list[str]) -> list[str]:
    found = []
    for path in paths:
        with open(path, "rb") as f:
            if int.from_bytes(f.read(8)[4:8], "little") != CHECKED_HASH:
                found.append(path)
    return found


def main() -> None:
    with open(sys.argv[1][1:], encoding="utf-8") as f:
        stamp, *pycs = f.read().splitlines()
    found = unchecked(pycs)
    if found:
        sys.exit(
            "--@rules_py//py:pyc_invalidation_mode=checked-hash cannot reuse bytecode that "
            "is not checked-hash: {}. Set precompile_invalidation_mode = \"checked_hash\" on "
            "the @rules_python target that precompiles it, or disable its precompilation.".format(
                ", ".join(found)
            )
        )
    with open(stamp, "w"):
        pass


if __name__ == "__main__":
    main()
