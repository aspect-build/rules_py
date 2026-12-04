"""Imports y only for type checking; y does the same with x."""

from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from typeonly.y import Y


class X:
    """Refers to Y in annotations only."""

    def pair(self, other: "Y") -> tuple["X", "Y"]:
        """Pairs this X with a Y."""
        return (self, other)
