"""A binary exports the bytecode of its sources and deps, not of its `data`."""

import os
import unittest


class ExportedPycTest(unittest.TestCase):
    def setUp(self) -> None:
        with open(os.environ["EXPORTED"]) as f:
            self.exported = {line.split(".")[0] for line in f.read().split()}

    def test_own_sources_and_deps(self) -> None:
        self.assertLessEqual({"mod", "libmod"}, self.exported)

    def test_data_targets(self) -> None:
        self.assertNotIn("tool", self.exported)


if __name__ == "__main__":
    unittest.main()
