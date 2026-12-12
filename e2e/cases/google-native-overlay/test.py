"""Regression for a regular top-level package plus a namespace-only native graft.

google 1.9.3 owns google/__init__.py; protobuf 6.33.5 contributes google/protobuf
and the google/_upb/_message extension module without a top-level __init__.py.
A flat install puts both in one google/ directory, so the venv merges them and
the copied extension module still loads.
"""

from pathlib import Path
import sysconfig

import google
import google.protobuf
from google.protobuf.internal import api_implementation


site_packages = Path(sysconfig.get_paths()["purelib"])
google_dir = site_packages / "google"

assert (google_dir / "__init__.py").samefile(google.__file__), google.__file__
assert Path(google.protobuf.__file__).parent.parent.samefile(google_dir), (
    google.protobuf.__file__
)
assert any(
    candidate.suffix in (".so", ".pyd")
    for candidate in (google_dir / "_upb").glob("_message.*")
), google_dir
assert api_implementation.Type() == "upb", api_implementation.Type()
