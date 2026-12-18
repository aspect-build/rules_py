"""Regression test: py_image_layer ships protobuf's Python runtime and omits descriptor sets."""

import os
import tarfile
import unittest


class NativeProtoImageLayerTest(unittest.TestCase):
    def test_layers_include_protobuf_runtime_and_omit_descriptor_set(self) -> None:
        layers = os.environ["LAYERS"].split()
        self.assertTrue(layers, "expected at least one layer tar")
        members: list[str] = []
        for path in layers:
            with tarfile.open(path, "r:gz") as tar:
                members.extend(tar.getnames())

        self.assertIn("./app.runfiles/_main/native_greeting_pb2.py", members)
        self.assertTrue(
            any(name.endswith("/google/protobuf/__init__.py") for name in members),
            "expected google/protobuf/__init__.py in image layers",
        )
        self.assertTrue(
            any(name.endswith("/google/protobuf/message.py") for name in members),
            "expected google/protobuf/message.py in image layers",
        )
        self.assertEqual(
            [name for name in members if name.endswith(".proto.bin")],
            [],
            "descriptor set .proto.bin must not be packaged into image layers",
        )


if __name__ == "__main__":
    unittest.main()
