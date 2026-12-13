"""A distribution's read_text works when the caller keeps no reference to it."""

import importlib.metadata

# Chained, so nothing holds the Distribution while read_text runs.
metadata = importlib.metadata.distribution("splitgraft_wheel").read_text("METADATA")
assert metadata is not None and "Name: splitgraft_wheel" in metadata
assert importlib.metadata.distribution("splitgraft_wheel").read_text("WHEEL") is None
