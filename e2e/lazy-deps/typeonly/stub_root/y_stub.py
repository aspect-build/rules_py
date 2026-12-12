"""A type-only helper under its own import root."""


class StubTag:
    """Marker type imported only under TYPE_CHECKING."""

    def __init__(self, label: str) -> None:
        self.label = label
