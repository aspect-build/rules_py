"""Starts another Python with `sys.executable`, and reports both venvs."""

import json
import subprocess
import sys

CHILD = "import sys; print(sys.prefix)"

if __name__ == "__main__":
    print(
        json.dumps(
            {
                "prefix": sys.prefix,
                "base_prefix": sys.base_prefix,
                "child": subprocess.check_output(
                    [sys.executable, "-c", CHILD], text=True
                ).strip(),
            }
        )
    )
