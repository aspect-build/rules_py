import os
import subprocess
import tempfile
import zipfile


def main() -> None:
    pex_path = os.environ["PEX_BIN"]
    with zipfile.ZipFile(pex_path) as zf:
        names = zf.namelist()
    matches = [n for n in names if n.endswith("share/custom_core/greeting.txt")]
    assert matches, f"wheel data file missing from PEX archive: {names[:30]}"

    with tempfile.TemporaryDirectory() as tmp:
        env = dict(os.environ)
        env["PEX_ROOT"] = tmp
        out = subprocess.check_output([pex_path], env=env, text=True).strip()
    assert out == "CORE=10", repr(out)


if __name__ == "__main__":
    main()
