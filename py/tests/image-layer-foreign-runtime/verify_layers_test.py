"""Verify foreign RulesPythonPyInfo leaves ship their runtime and omit compile-only deps."""

import os
import tarfile
import unittest

PREFIX = "./app.runfiles/_main/py/tests/image-layer-foreign-runtime/"


class ForeignRuntimeLayersTest(unittest.TestCase):
    def test_runtime_included_and_compile_dep_omitted(self) -> None:
        layers = os.environ["LAYERS"].split()
        pkg_members: list[str] = []
        for path in layers:
            with tarfile.open(path, "r:gz") as tar:
                pkg_members.extend(
                    name for name in tar.getnames() if name.startswith(PREFIX)
                )

        self.assertIn(PREFIX + "generated.py", pkg_members)
        self.assertIn(PREFIX + "hidden_runtime.py", pkg_members)
        self.assertNotIn(PREFIX + "fake.proto.bin", pkg_members)


if __name__ == "__main__":
    unittest.main()
