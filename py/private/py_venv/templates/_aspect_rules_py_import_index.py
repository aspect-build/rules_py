"""Load wheel and first-party imports from a compact Bazel virtualenv.

The generated TSV records wheel modules (I), wheel metadata (D), original
retained/virtual root order (R), virtual top-level modules (P), and virtual
namespace children (N). Virtual roots never enter sys.path.

This module is imported from a .pth file at every interpreter startup, so it
imports only os and sys up front and anything heavier on first use.
"""

from __future__ import annotations

import os
import sys

TYPE_CHECKING = False
if TYPE_CHECKING:
    from collections.abc import Callable, Iterator, Sequence
    from importlib.machinery import ModuleSpec
    from importlib.metadata import Distribution, DistributionFinder
    from pathlib import Path
    from types import ModuleType
    from typing import Any


class _Index:
    """The parsed import index. Every path is absolute and normalized."""

    def __init__(self, site_packages: str) -> None:
        self.site_packages = site_packages
        # Top-level wheel module -> the wheel site-packages roots providing it.
        self.wheel_roots: dict[str, tuple[str, ...]] = {}
        # Normalized distribution name -> (metadata directory, wheel root).
        self.distributions: dict[str, list[tuple[str, str]]] = {}
        # Every import root, in original sys.path order (R records).
        self.import_roots: list[str] = []
        # Position in import_roots -> root, for roots kept on sys.path (K).
        self.retained_roots: dict[int, str] = {}
        # First-party module or namespace -> positions in import_roots.
        self.first_party: dict[str, tuple[int, ...]] = {}
        # Caches filled on demand.
        self._namespace_portions: dict[str, dict[str, int]] = {}
        self.metadata_text: dict[tuple[str, str], str | None] = {}

    def root(self, relative_root: str) -> str:
        return os.path.normpath(os.path.join(self.site_packages, relative_root))

    def distribution_records(self) -> Iterator[tuple[str, str]]:
        for records in self.distributions.values():
            yield from records

    def namespace_portions(self, namespace: str) -> dict[str, int]:
        """Map each indexed directory of `namespace` to its root position."""
        portions = self._namespace_portions.get(namespace)
        if portions is None:
            directory = namespace.replace(".", os.sep)
            portions = {
                os.path.join(self.import_roots[position], directory): position
                for position in self.first_party[namespace]
            }
            self._namespace_portions[namespace] = portions
        return portions


def _normalize_distribution_name(name: str) -> str:
    normalized = name.lower().replace("-", "_").replace(".", "_")
    while "__" in normalized:
        normalized = normalized.replace("__", "_")
    return normalized


def _load_index(index_path: str, site_packages: str) -> _Index:
    index = _Index(site_packages)
    with open(index_path, encoding="utf-8") as index_file:
        for line in index_file:
            kind, name, value = line.rstrip("\r\n").split("\t", 2)
            if kind == "I":
                index.wheel_roots[name] = tuple(map(index.root, value.split("\t")))
            elif kind == "D" and name.endswith((".dist-info", ".egg-info")):
                stem = name.rsplit(".", 1)[0]
                key = _normalize_distribution_name(stem.partition("-")[0])
                record = (name, index.root(value))
                index.distributions.setdefault(key, []).append(record)
            elif kind == "R" and name in {"K", "F"} and "\t" not in value:
                root = index.root(value)
                if name == "K":
                    index.retained_roots[len(index.import_roots)] = root
                index.import_roots.append(root)
            elif kind in {"P", "N"} and ("." in name) == (kind == "N"):
                index.first_party[name] = tuple(map(int, value.split("\t")))
            else:
                raise ValueError(f"Invalid Python import index record in {index_path}")
    return index


def _insert_virtual_roots(
    index: _Index, search_paths: list[str], positions: Sequence[int]
) -> None:
    """Insert the virtual roots at `positions` into `search_paths` in place.

    Each virtual root goes right after the last retained root that preceded
    it in the original root order, or right after site-packages if none did.
    This reproduces the order the roots would have had on sys.path.
    """
    site_packages_position = search_paths.index(index.site_packages)
    live_retained_roots = [
        (position, search_paths.index(root))
        for position, root in index.retained_roots.items()
        if root in search_paths
    ]

    insertion_groups: dict[int, list[str]] = {}
    for position in positions:
        virtual_root = index.import_roots[position]
        if virtual_root in search_paths:
            continue
        insert_at = site_packages_position + 1
        for root_position, path_position in live_retained_roots:
            if root_position > position:
                insert_at = path_position
                break
            insert_at = path_position + 1
        insertion_groups.setdefault(insert_at, []).append(virtual_root)

    # Insert from the end so earlier indices stay valid.
    for insert_at in sorted(insertion_groups, reverse=True):
        search_paths[insert_at:insert_at] = insertion_groups[insert_at]


def _top_level_search_paths(
    index: _Index, fullname: str, is_bridge: bool
) -> list[str] | None:
    """The sys.path a top-level import would see with its indexed roots.

    Indexed roots follow site-packages, so the stdlib still shadows an
    indexed module of the same name, as it would on sys.path.
    """
    wheel_roots = index.wheel_roots.get(fullname)
    first_party_positions = index.first_party.get(fullname)
    if wheel_roots is None and first_party_positions is None:
        return sys.path if is_bridge else None

    try:
        site_packages_position = sys.path.index(index.site_packages)
    except ValueError:
        return None

    # Build a copy: sys.path itself is never modified.
    search_paths = list(sys.path)
    if first_party_positions is not None:
        _insert_virtual_roots(index, search_paths, first_party_positions)
    if wheel_roots is not None:
        after_site_packages = site_packages_position + 1
        search_paths[after_site_packages:after_site_packages] = wheel_roots
    return search_paths


class _IndexedImportFinder:
    """A meta path finder that runs PathFinder over indexed search paths."""

    def __init__(
        self,
        index: _Index,
        index_path: str,
        path_finder: Any,
        bridges: dict[str, Callable[[_Index, ModuleType], None]],
    ) -> None:
        self._aspect_rules_py_import_index = index_path
        self._index = index
        self._path_finder = path_finder
        self._bridges = bridges
        # Namespace pruning is only safe with the import hooks seen here.
        self._initial_path_hooks = tuple(sys.path_hooks)

    def find_spec(
        self,
        fullname: str,
        path: Sequence[str] | None = None,
        target: ModuleType | None = None,
    ) -> ModuleSpec | None:
        if path is not None:
            search_paths = self._pruned_namespace_paths(fullname, path)
            if search_paths is None:
                return None
            return self._resolve_spec(fullname, search_paths, target)

        if "." in fullname:
            return None
        bridge = self._bridges.get(fullname)
        search_paths = _top_level_search_paths(
            self._index, fullname, bridge is not None
        )
        if search_paths is None:
            return None
        spec = self._resolve_spec(fullname, search_paths, target)
        if bridge is not None and spec is not None and spec.loader is not None:
            _run_after_exec(spec, lambda module: bridge(self._index, module))
        return spec

    def iter_modules(self, prefix: str = "") -> Iterator[tuple[str, bool]]:
        for fullname in {**self._index.wheel_roots, **self._index.first_party}:
            if "." in fullname:
                continue
            spec = self.find_spec(fullname)
            if spec is not None:
                yield prefix + fullname, spec.submodule_search_locations is not None

    def _can_prune(self, fullname: str, path: Sequence[str]) -> bool:
        """Whether `path`, a parent namespace's __path__, is safe to prune.

        Pruning reimplements part of PathFinder, so it applies only when
        nothing could change the result: this finder runs right before
        PathFinder, no import hooks were added, and `path` is the parent's
        live namespace path.
        """
        if fullname not in self._index.first_party or "." not in fullname:
            return False
        if tuple(sys.path_hooks) != self._initial_path_hooks:
            return False
        try:
            next_finder = sys.meta_path[sys.meta_path.index(self) + 1]
        except (ValueError, IndexError):
            return False
        if next_finder is not self._path_finder:
            return False
        parent_name = fullname.rpartition(".")[0]
        parent = sys.modules.get(parent_name)
        if getattr(parent, "__path__", None) is not path:
            return False
        return hasattr(path, "_path_finder") and parent_name in self._index.first_party

    def _pruned_namespace_paths(
        self, fullname: str, path: Sequence[str]
    ) -> list[str] | None:
        """`path` without the indexed portions that cannot hold `fullname`.

        Returns None when nothing would be pruned, leaving the import to
        PathFinder.
        """
        if not self._can_prune(fullname, path):
            return None
        parent_name = fullname.rpartition(".")[0]
        known_portions = self._index.namespace_portions(parent_name)
        child_owners = frozenset(self._index.first_party[fullname])

        search_paths = []
        removed_portion = False
        # Prune only indexed portions; preserve physical and custom importers.
        for portion in path:
            owner = known_portions.get(portion)
            if owner is None or owner in child_owners:
                search_paths.append(portion)
                continue
            importer = sys.path_importer_cache.get(portion)
            if importer is not None and type(importer).__name__ != "FileFinder":
                search_paths.append(portion)
                continue
            removed_portion = True
        return search_paths if removed_portion else None

    def _resolve_spec(
        self, fullname: str, search_paths: Sequence[str], target: ModuleType | None
    ) -> ModuleSpec | None:
        spec = self._path_finder.find_spec(fullname, search_paths, target)
        if spec is not None and spec.loader is None:
            # A namespace package: recompute its path through this finder.
            namespace_paths = spec.submodule_search_locations
            if hasattr(namespace_paths, "_path_finder"):
                namespace_paths._path_finder = self._refresh_namespace
        return spec

    def _refresh_namespace(
        self, namespace: str, parent_paths: Sequence[str]
    ) -> ModuleSpec | None:
        parent_name, separator, _ = namespace.rpartition(".")
        if not separator:
            return self.find_spec(namespace)
        parent = sys.modules.get(parent_name)
        current_paths = getattr(parent, "__path__", None)
        if current_paths is not None:
            spec = self.find_spec(namespace, current_paths)
            if spec is not None:
                return spec
        return self._path_finder.find_spec(namespace, parent_paths)


def _run_after_exec(spec: ModuleSpec, callback: Callable[[ModuleType], None]) -> None:
    original_exec_module = spec.loader.exec_module

    def exec_module(module: ModuleType) -> None:
        original_exec_module(module)
        callback(module)

    spec.loader.exec_module = exec_module


def _patch_pkgutil(index: _Index, module: ModuleType) -> None:
    """Make pkgutil.extend_path find portions in indexed roots."""
    original_extend_path = module.extend_path

    def extend_path(path: list[str], name: str) -> list[str]:
        path = original_extend_path(path, name)
        if not isinstance(path, list):
            return path
        package = name.replace(".", os.sep)
        # Wheel portions first: site-packages precedes first-party roots.
        roots = list(index.wheel_roots.get(name.partition(".")[0], ()))
        roots.extend(
            index.import_roots[position]
            for position in index.first_party.get(name, ())
        )
        for root in roots:
            portion = os.path.join(root, package)
            if portion not in path and os.path.isdir(portion):
                path.append(portion)
        return path

    module.extend_path = extend_path


def _register_pkg_resources(index: _Index, module: ModuleType) -> None:
    """Add the indexed distributions to setuptools' working set."""
    for metadata_directory, wheel_root in index.distribution_records():
        metadata_path = os.path.join(wheel_root, metadata_directory)
        metadata = module.PathMetadata(wheel_root, metadata_path)
        distribution = module.Distribution.from_location(
            index.site_packages,
            metadata_directory,
            metadata,
        )
        module.working_set.add(distribution, entry=index.site_packages, insert=False)
        # Set the real location after activation to keep it off sys.path.
        distribution.location = wheel_root


def _register_importlib_metadata(index: _Index, module: ModuleType) -> None:
    """Patch the importlib_metadata backport's own metadata finder."""
    # The backport replaces PathFinder with its own metadata resolver.
    metadata_finder_type = getattr(module, "MetadataPathFinder", None)
    if metadata_finder_type is None:
        return
    metadata_finder = next(
        (finder for finder in sys.meta_path if type(finder) is metadata_finder_type),
        None,
    )
    if metadata_finder is not None:
        _install_distribution_resolver(index, metadata_finder, module)


def _install_distribution_resolver(
    index: _Index, finder: Any, metadata_module: ModuleType | None = None
) -> None:
    """Make `finder.find_distributions` yield the indexed distributions.

    They are yielded where site-packages appears in the search path, as if
    their metadata lived there.
    """
    original_find_distributions = finder.find_distributions
    site_key = os.path.normcase(os.path.abspath(index.site_packages))

    def find_distributions(
        context: DistributionFinder.Context | None = None,
    ) -> Iterator[Distribution]:
        requested_name = getattr(context, "name", None)
        if requested_name:
            records = index.distributions.get(
                _normalize_distribution_name(requested_name)
            )
            if records is None:
                yield from original_find_distributions(context)
                return
        else:
            records = index.distribution_records()

        search_paths = list(getattr(context, "path", sys.path))
        site_packages_position = next(
            (
                position
                for position, path in enumerate(search_paths)
                if os.path.normcase(os.path.abspath(os.fspath(path))) == site_key
            ),
            None,
        )
        if site_packages_position is None:
            # PathFinder's default context is not None: pass no argument at all.
            if context is None:
                yield from original_find_distributions()
            else:
                yield from original_find_distributions(context)
            return

        if metadata_module is None:
            from importlib.metadata import DistributionFinder, PathDistribution
        else:
            DistributionFinder = metadata_module.DistributionFinder
            PathDistribution = metadata_module.PathDistribution
        from pathlib import Path

        context_values = {} if context is None else vars(context).copy()
        # Insert indexed metadata at site-packages' original sys.path position.
        context_values["path"] = search_paths[: site_packages_position + 1]
        yield from original_find_distributions(
            DistributionFinder.Context(**context_values)
        )

        for metadata_directory, wheel_root in records:
            yield _cached_distribution(
                index, PathDistribution, Path(wheel_root) / metadata_directory
            )

        trailing_paths = search_paths[site_packages_position + 1 :]
        if trailing_paths:
            context_values["path"] = trailing_paths
            yield from original_find_distributions(
                DistributionFinder.Context(**context_values)
            )

    if isinstance(finder, type):
        finder.find_distributions = staticmethod(find_distributions)
    else:
        finder.find_distributions = find_distributions


def _cached_distribution(
    index: _Index, distribution_type: type[Distribution], metadata_path: Path
) -> Distribution:
    """A distribution whose frequently read metadata files are cached."""
    distribution = distribution_type(metadata_path)
    original_read_text = distribution_type.read_text
    canonical_path = os.path.normcase(os.path.abspath(os.fspath(metadata_path)))

    def read_text(filename: str) -> str | None:
        # Read through a fresh instance for the same path: `distribution`
        # may already be gone (`distribution(name).read_text(...)` keeps no
        # reference), and holding it here would make a reference cycle.
        return original_read_text(distribution_type(metadata_path), filename)

    def cached_read_text(filename: str) -> str | None:
        if filename not in ("entry_points.txt", "METADATA", "PKG-INFO"):
            return read_text(filename)

        cache_key = (canonical_path, filename)
        try:
            return index.metadata_text[cache_key]
        except KeyError:
            # Indexed wheel runfiles are immutable, including absent files.
            text = read_text(filename)
            index.metadata_text[cache_key] = text
            return text

    # An instance attribute keeps the concrete type, unlike a subclass.
    distribution.read_text = cached_read_text
    return distribution


def install_import_index() -> None:
    """Resolve indexed imports without projecting packages or expanding sys.path."""
    site_packages = os.path.dirname(__file__)
    index_path = os.path.join(site_packages, ".aspect_rules_py_import_index")

    for finder in sys.meta_path:
        if getattr(finder, "_aspect_rules_py_import_index", None) == index_path:
            return

    path_finder = next(
        finder
        for finder in sys.meta_path
        if getattr(finder, "__name__", None) == "PathFinder"
    )
    index = _load_index(index_path, site_packages)

    # Each bridge patches its module right after the finder executes it.
    # setuptools and the backport maintain separate metadata registries.
    bridges = {"pkgutil": _patch_pkgutil}
    if index.distributions:
        bridges["pkg_resources"] = _register_pkg_resources
        bridges["importlib_metadata"] = _register_importlib_metadata

    finder = _IndexedImportFinder(index, index_path, path_finder, bridges)
    sys.meta_path.insert(sys.meta_path.index(path_finder), finder)

    # Patch bridge modules that were imported before this finder existed.
    pkgutil_module = sys.modules.get("pkgutil")
    if pkgutil_module is not None:
        _patch_pkgutil(index, pkgutil_module)

    if index.distributions:
        importlib_metadata = sys.modules.get("importlib_metadata")
        if hasattr(importlib_metadata, "MetadataPathFinder"):
            _register_importlib_metadata(index, importlib_metadata)
        else:
            _install_distribution_resolver(index, path_finder)

    pkg_resources = sys.modules.get("pkg_resources")
    if hasattr(pkg_resources, "working_set"):
        _register_pkg_resources(index, pkg_resources)


install_import_index()
