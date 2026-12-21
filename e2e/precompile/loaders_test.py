"""Imports load the bytecode the explicit precompile mode ships, from the paths CPython looks up."""

import os
import sys

import greet
import legacy
import report

EXPECTED = {
    "off": {
        "greet": "greet loader=SourceFileLoader source=1 pycache=0",
        "legacy": "legacy loader=SourceFileLoader source=1 pycache=0",
    },
    "pycache": {
        "greet": "greet loader=SourceFileLoader source=1 pycache=1",
        "legacy": "legacy loader=SourceFileLoader source=1 pycache=1",
    },
    "sourceless": {
        "greet": "greet loader=SourcelessFileLoader source=0 pycache=0",
        "legacy": "legacy loader=SourceFileLoader source=1 pycache=1",
    },
}[os.environ["EXPECT"]]

failures = []
for module in (greet, legacy):
    got = report.describe(module)
    if got != EXPECTED[module.__name__]:
        failures.append("expected {!r}, got {!r}".format(EXPECTED[module.__name__], got))
if not sys.flags.dont_write_bytecode:
    failures.append("the interpreter writes bytecode, so a hit could be its own")
if failures:
    sys.exit("\n".join(failures))
