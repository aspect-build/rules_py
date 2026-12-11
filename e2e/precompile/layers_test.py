"""The app's image layers carry each first-party source as the flag's mode says."""

import os
import sys
import tarfile

with open(sys.argv[1], encoding="utf-8") as f:
    mode = f.read().strip()
names = set()
for layer in sys.argv[2:]:
    with tarfile.open(layer) as tar:
        names.update(tar.getnames())


def shipped(suffix: str) -> bool:
    return any(name.endswith(suffix) for name in names)


expected = {
    "off": {"/greet.py": True, "/__pycache__/greet.cpython-312.pyc": False, "/greet.pyc": False},
    "pycache": {"/greet.py": True, "/__pycache__/greet.cpython-312.pyc": True, "/greet.pyc": False},
    "sourceless": {
        "/greet.py": False,
        "/__pycache__/greet.cpython-312.pyc": False,
        "/greet.pyc": True,
        "/_aspect_rules_py_import_index.py": False,
    },
}[mode]
failures = [
    "{}: expected {} to be {}".format(mode, suffix, "shipped" if want else "absent")
    for suffix, want in expected.items()
    if shipped(suffix) != want
]
if failures:
    sys.exit("\n".join(failures) + "\nlayers: " + ", ".join(os.path.basename(layer) for layer in sys.argv[2:]))
