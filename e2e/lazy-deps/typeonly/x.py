"""Imports y only for type checking; y does the same with x."""

from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from typeonly.y import Y


class X:
    """Refers to Y in annotations only."""

    def pair(self, other: "Y | None") -> tuple["X", "Y | None"]:
        """Pairs this X with a Y or None."""
        return (self, other)
