"""Describes how a module was loaded: its loader and the files beside it."""

import importlib.util
import os
from types import ModuleType


def describe(module: ModuleType) -> str:
    spec = module.__spec__
    assert spec is not None and spec.origin is not None
    origin = spec.origin
    source = origin[:-1] if origin.endswith(".pyc") else origin
    pycache = importlib.util.cache_from_source(source)
    return "{} loader={} source={} pycache={}".format(
        module.__name__,
        type(spec.loader).__name__,
        int(os.path.exists(source)),
        int(os.path.exists(pycache)),
    )
