"""Imports a rules_python library whose package declares no `.lazy` node."""

from no_node.rp import rp

assert rp.VALUE == "rp"
