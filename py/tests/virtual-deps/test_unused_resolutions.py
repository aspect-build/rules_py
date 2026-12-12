import importlib
import sys
import unittest
from pathlib import Path


class UnusedResolutionsExcludedTest(unittest.TestCase):
    def test_declared_virtual_dep_is_importable(self) -> None:
        cowsay = importlib.import_module("cowsay")
        self.assertEqual(cowsay.__name__, "cowsay")

    def test_undeclared_wheel_resolution_is_not_importable(self) -> None:
        with self.assertRaises(ModuleNotFoundError):
            importlib.import_module("pytest")

    def test_undeclared_first_party_resolution_is_not_importable(self) -> None:
        with self.assertRaises(ModuleNotFoundError):
            importlib.import_module("mod")

    def test_undeclared_resolutions_absent_from_site_packages_and_sys_path(self) -> None:
        site_packages = [
            Path(p)
            for p in sys.path
            if Path(p).name == "site-packages" and Path(p).is_dir()
        ]
        self.assertTrue(site_packages)
        for sp in site_packages:
            entries = {entry.name for entry in sp.iterdir()}
            self.assertIn("cowsay", entries)
            self.assertNotIn("pytest", entries)
            self.assertNotIn("_pytest", entries)
        for entry in sys.path:
            self.assertNotIn("unused_pkg", entry)


if __name__ == "__main__":
    unittest.main()
