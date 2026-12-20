"""Calls into a, whose deferred imports reach b and c."""

from runtime import a

if __name__ == "__main__":
    print(a.value())
