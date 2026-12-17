"""A main compiled by a transitive dep runs as colocated bytecode without its source."""

import os
import tarfile
import unittest

ENTRY_PREFIX = "./app.runfiles/_main/py/tests/pyc/sourceless/entry/"


class DeepMainTest(unittest.TestCase):
    def test_runs_colocated_bytecode_without_source(self) -> None:
        self.assertTrue(__file__.endswith("deep_entry.pyc"), __file__)
        source_path = __file__[:-1]
        self.assertFalse(
            os.path.exists(source_path),
            f"source shipped alongside bytecode: {source_path}",
        )

    def test_image_layer_ships_bytecode_without_source(self) -> None:
        layers = os.environ["LAYERS"].split()
        entry_members: list[str] = []
        for path in layers:
            with tarfile.open(path, "r:gz") as tar:
                entry_members.extend(
                    name for name in tar.getnames() if name.startswith(ENTRY_PREFIX)
                )
        self.assertIn(ENTRY_PREFIX + "deep_entry.pyc", entry_members)
        self.assertNotIn(ENTRY_PREFIX + "deep_entry.py", entry_members)


if __name__ == "__main__":
    unittest.main()
