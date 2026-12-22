"""Regression for #1666: a companion wheel of extension modules must be importable.

sqlglot ships the pure-Python package and sqlglotc ships only mypyc-compiled
modules into the same sqlglot/ directory, with no __init__.py of its own. A
flat install puts both in one directory and the import system prefers the
extension module over the source file.
"""

from importlib.machinery import EXTENSION_SUFFIXES
from pathlib import Path
import sysconfig

import sqlglot.errors


site_packages = Path(sysconfig.get_paths()["purelib"])
sqlglot_dir = site_packages / "sqlglot"
errors_path = Path(sqlglot.errors.__file__)

assert errors_path.name.endswith(tuple(EXTENSION_SUFFIXES)), errors_path
assert errors_path.parent.samefile(sqlglot_dir), (errors_path, sqlglot_dir)
assert (sqlglot_dir / "errors.py").is_file(), sqlglot_dir
assert sqlglot.parse_one("select 1").sql() == "SELECT 1"
