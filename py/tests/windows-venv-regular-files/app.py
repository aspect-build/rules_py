"""Uses the venv in the ways that start another Python, and reports each."""

import json
import multiprocessing
import subprocess
import sys

CHILD = "import sys, first_party; print(sys.prefix)"


def prefix_in_worker(_: int) -> str:
    import first_party  # noqa: F401

    return sys.prefix


if __name__ == "__main__":
    import first_party  # noqa: F401

    with multiprocessing.get_context("spawn").Pool(1) as pool:
        worker = pool.map(prefix_in_worker, [0])[0]
    print(
        json.dumps(
            {
                "version": list(sys.version_info[:2]),
                "prefix": sys.prefix,
                "base_prefix": sys.base_prefix,
                "child": subprocess.check_output(
                    [sys.executable, "-c", CHILD], text=True
                ).strip(),
                "worker": worker,
            }
        )
    )
