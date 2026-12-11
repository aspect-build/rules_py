import os
import sys
import unittest

import requests
import requests_toolbelt
import urllib3


class ConflictGroupTest(unittest.TestCase):
    def test_selects_group_versions(self) -> None:
        self.assertIsNotNone(requests_toolbelt)
        self.assertIsNotNone(urllib3)
        expected = (
            os.environ["EXPECTED_LINUX_REQUESTS"]
            if sys.platform == "linux"
            else os.environ["EXPECTED_OTHER_REQUESTS"]
        )
        self.assertEqual(requests.__version__, expected)


if __name__ == "__main__":
    unittest.main()
