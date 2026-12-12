"""Every deferred import of the cycle resolves from the test's runfiles."""

from runtime import a, b

assert a.value() == "ab", a.value()
assert b.value() == "bac", b.value()
print("lazy imports resolved")
