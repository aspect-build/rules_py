import importlib.metadata
from pathlib import Path
import site
import subprocess
import sys

import shared_pkg
import shared_pkg.ext


def main() -> None:
    assert shared_pkg.core_val() == 10
    assert shared_pkg.ext.ext_val() == 32
    assert importlib.metadata.version("custom-core") == "1.0"
    assert importlib.metadata.version("custom-ext") == "1.0"

    # Verify PySiteMerge materialized a merged directory (not a single-wheel symlink).
    sp = Path(site.getsitepackages()[0])
    merged_dir = sp / "shared_pkg"
    assert merged_dir.is_dir() and not merged_dir.is_symlink(), f"expected merged dir at {merged_dir}"
    assert (merged_dir / "__init__.py").is_file()
    assert (merged_dir / "ext.py").is_file()

    data_file = Path(sys.prefix) / "share" / "custom_core" / "greeting.txt"
    assert data_file.is_file(), f"data file missing from {sys.prefix}: {data_file}"
    assert data_file.read_text(encoding="utf-8").strip() == "hello-custom-data"

    cli = Path(sys.prefix) / "bin" / "custom-cli"
    assert cli.is_file(), f"console script missing: {cli}"
    out = subprocess.check_output([str(cli)], text=True).strip()
    assert out == "cli-ok", repr(out)


if __name__ == "__main__":
    main()
