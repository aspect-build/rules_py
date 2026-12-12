"""Verify include_project_dependencies = False excludes project.dependencies."""

import importlib

import iniconfig

assert iniconfig.__file__

try:
    importlib.import_module("colorama")
except ModuleNotFoundError:
    pass
else:
    raise AssertionError("colorama should not be importable when include_project_dependencies = False")
