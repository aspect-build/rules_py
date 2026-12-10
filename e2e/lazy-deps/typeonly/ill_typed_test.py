"""Ill-typed consumer of x: fails ty only if Y resolved through type_deps."""

from typeonly.x import X

bad = X().pair(123)
