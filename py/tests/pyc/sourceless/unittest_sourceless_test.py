"""py_unittest_test loads its test file from the bytecode sourceless ships."""

import unittest


class SourcelessUnittestTest(unittest.TestCase):
    def test_loaded_from_bytecode(self) -> None:
        self.assertTrue(__file__.endswith("unittest_sourceless_test.pyc"), __file__)


if __name__ == "__main__":
    unittest.main()
