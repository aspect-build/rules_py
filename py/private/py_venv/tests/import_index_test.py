"""Exercise wheel projection and first-party namespace index records."""

from pathlib import Path
import tempfile
import unittest

from import_index import generate


class ImportIndexTest(unittest.TestCase):
    def _generate(self, records: list[str]) -> tuple[list[str], list[str]]:
        with tempfile.TemporaryDirectory(prefix="import-index-test-") as directory:
            path = Path(directory) / "records"
            path.write_text("\n".join(records) + "\n", encoding="utf-8")
            index, pth = generate(
                records_path=str(path),
                workspace="_main",
                escape="../../..",
                venv_escape="../..",
            )
        return index.splitlines(), pth.splitlines()

    def test_virtual_wheels_preserve_owner_and_metadata_order(self) -> None:
        index, _ = self._generate(
            [
                "R\t_main",
                "W\tnamespace\texternal/shared",
                "M\tfirst-1.dist-info\texternal/shared",
                "W\todd_name\texternal/shared",
                "W\tnamespace\texternal/shared-extra",
                "W\tnamespace\texternal/shared",
                "W\tnative\texternal/shared-extra",
                "M\tsecond-1.egg-info\texternal/shared-extra",
            ]
        )

        self.assertEqual(
            [row for row in index if row.startswith(("I\t", "D\t"))],
            [
                "I\tnamespace\t../../../external/shared\t../../../external/shared-extra",
                "I\todd_name\t../../../external/shared",
                "I\tnative\t../../../external/shared-extra",
                "D\tfirst-1.dist-info\t../../../external/shared",
                "D\tsecond-1.egg-info\t../../../external/shared-extra",
            ],
        )

    def test_first_party_target_requires_no_wheel_records(self) -> None:
        index, pth = self._generate(
            [
                "R\t_main/project",
                "S\tproject/service.py",
            ]
        )

        self.assertIn("P\tservice\t1", index)
        self.assertFalse(any(row.startswith(("I\t", "D\t")) for row in index))
        self.assertTrue(any("_aspect_rules_py_import_index" in row for row in pth))

    def test_workspace_root_is_indexed_like_nested_roots(self) -> None:
        index, pth = self._generate(
            [
                "R\t_main",
                "R\t_main/project",
                "S\tproject/service.py",
                "S\ttool.py",
            ]
        )

        self.assertIn("R\tF\t../../../_main", index)
        self.assertIn("R\tF\t../../../_main/project", index)
        # `import project.service` still resolves through the workspace root.
        self.assertIn("P\tproject\t1", index)
        self.assertIn("P\ttool\t1", index)
        self.assertIn("P\tservice\t2", index)
        self.assertNotIn("../../../_main", pth)

    def test_shared_first_party_namespaces_retain_each_owner(self) -> None:
        index, _ = self._generate(
            [
                "R\t_main/first",
                "R\t_main/second",
                "S\tfirst/shared/one.py",
                "S\tsecond/shared/two.py",
            ]
        )

        self.assertIn("P\tshared\t1\t2", index)
        self.assertIn("N\tshared.one\t1", index)
        self.assertIn("N\tshared.two\t2", index)

    def test_namespaces_below_regular_packages_are_not_indexed(self) -> None:
        index, _ = self._generate(
            [
                "R\t_main/first",
                "R\t_main/second",
                "S\tfirst/shared/__init__.py",
                "S\tfirst/shared/b/c/x.py",
                "S\tsecond/shared/__init__.py",
                "S\tsecond/shared/b/c/y.py",
            ]
        )

        self.assertIn("P\tshared\t1\t2", index)
        self.assertEqual([row for row in index if row.startswith("N\t")], [])

    def test_unknown_layout_site_packages_emits_plain_path_before_addsitedir(self) -> None:
        index, pth = self._generate(
            [
                "R\texternal/wheel/site-packages",
            ]
        )

        self.assertIn("R\tK\t../../../external/wheel/site-packages", index)
        plain_idx = pth.index("../../../external/wheel/site-packages")
        self.assertIn("site.addsitedir(", pth[plain_idx + 1])


if __name__ == "__main__":
    unittest.main()
