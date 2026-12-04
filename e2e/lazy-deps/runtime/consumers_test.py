"""Image layers and PEX files carry the libraries an executable materialized from lazy_deps."""

import sys
import tarfile
import unittest
import zipfile


def _layer_members() -> list[str]:
    members = []
    for path in sys.argv[1:]:
        if path.endswith(".tar.gz"):
            with tarfile.open(path, "r:gz") as tar:
                members.extend(tar.getnames())
    return members


def _pex_entries() -> list[str]:
    pexes = [path for path in sys.argv[1:] if path.endswith(".pex")]
    if len(pexes) != 1:
        raise AssertionError("expected one pex, got {}".format(sys.argv[1:]))
    with zipfile.ZipFile(pexes[0]) as zf:
        return zf.namelist()


def _has(names: list[str], suffix: str) -> bool:
    return any(name.endswith(suffix) for name in names)


class ConsumersTest(unittest.TestCase):
    def test_layers_carry_the_lazy_libraries(self) -> None:
        members = _layer_members()
        for source in ("runtime/a.py", "runtime/b.py", "runtime/c.py"):
            self.assertTrue(_has(members, source), source)
        self.assertTrue(any("/coverage/" in name for name in members), "the wheel of c")
        self.assertTrue(_has(members, "runtime/lazy_data.txt"), "a file without PyInfo in lazy_deps")

    def test_the_pex_carries_the_lazy_libraries(self) -> None:
        entries = _pex_entries()
        for source in ("runtime/a.py", "runtime/b.py", "runtime/c.py"):
            self.assertTrue(_has(entries, source), source)
        self.assertTrue(any(name.startswith(".deps/coverage-") for name in entries), "the wheel of c, as a dependency")
        self.assertFalse(any("whl_install" in name for name in entries), "a wheel install tree shipped as sources")


if __name__ == "__main__":
    unittest.main(argv=sys.argv[:1])
