#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
bazel --nosystem_rc --nohome_rc build //:dist
bin=$(bazel --nosystem_rc --nohome_rc info bazel-bin)
python3 - "$bin/dist/toy_answer-1.0.0-py3-none-any.whl" <<'PY'
import sys
from zipfile import ZipFile
with ZipFile(sys.argv[1]) as wheel:
    assert any(name.endswith("answer.py") for name in wheel.namelist())
    assert any(name.endswith(".dist-info/WHEEL") for name in wheel.namelist())
print("Toy wheel processing passed without an execution image")
PY
