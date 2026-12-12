"""Import the colliding modules directly, so the winner is checked on Windows too."""

import sys

import collision_order
from collision_namespace import shared

expected = sys.argv[1]
assert collision_order.VALUE == expected, (collision_order.VALUE, expected)
assert shared.VALUE == expected, (shared.VALUE, expected)
