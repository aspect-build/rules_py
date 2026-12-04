"""Imports x only for type checking, closing a cycle with x."""

from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from typeonly.x import X


class Y:
    """Refers to X in annotations only."""

    def pair(self, other: "X") -> tuple["Y", "X"]:
        """Pairs this Y with an X."""
        return (self, other)
