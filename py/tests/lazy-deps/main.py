"""Without --experimental_dormant_deps, lazy_deps run and type_deps stay type-only."""

import importlib.util
import sys

import a

assert a.ping() == "pong"
if importlib.util.find_spec("types_only") is not None:
    sys.exit("type_deps leaked 'types_only' onto sys.path")
print("ok")
