import hashlib

from typing import Protocol, TypeVar
from collections.abc import Sequence

import pytest


class _HasNodeId(Protocol):
    @property
    def nodeid(self) -> str: ...


_Item = TypeVar("_Item", bound=_HasNodeId)


class _OptionGroup(Protocol):
    def addoption(self, *args: str, **kwargs: object) -> None: ...


class _Parser(Protocol):
    def getgroup(self, name: str) -> _OptionGroup: ...


class _Options(Protocol):
    verbose: int


class _Node(Protocol):
    @property
    def nodeid(self) -> str: ...


class _Config(Protocol):
    @property
    def option(self) -> _Options: ...

    def getoption(self, name: str) -> int: ...


def positive_int(x: str | int) -> int:
    value = int(x)
    if value < 0:
        raise ValueError(f"Argument {value} must be positive")
    return value


def filter_items_by_shard(
    items: Sequence[_Item], shard_id: int, num_shards: int
) -> list[_Item]:
    """Computes `items` that should be tested in `shard_id` out of `num_shards` total shards."""
    # Rank by a stable key before round-robin assignment so independent pytest
    # processes agree on membership without creating uneven shard sizes.
    ranked_items = sorted(
        items, key=lambda item: hashlib.sha256(item.nodeid.encode()).digest()
    )
    shard_by_nodeid = {item.nodeid: i % num_shards for i, item in enumerate(ranked_items)}
    return [item for item in items if shard_by_nodeid[item.nodeid] == shard_id]


class ShardPlugin:
    @staticmethod
    def pytest_addoption(parser: _Parser) -> None:
        """Add pytest-shard specific configuration parameters."""
        group = parser.getgroup("shard")
        group.addoption(
            "--shard-id",
            dest="shard_id",
            type=positive_int,
            default=0,
            help="Number of this shard.",
        )
        group.addoption(
            "--num-shards",
            dest="num_shards",
            type=positive_int,
            default=1,
            help="Total number of shards.",
        )

    @staticmethod
    def pytest_report_collectionfinish(config: _Config, items: Sequence[_Node]) -> str:
        """Log how many and, if verbose, which items are tested in this shard."""
        msg = f"Running {len(items)} items in this shard"
        if config.option.verbose > 0 and config.getoption("num_shards") > 1:
            msg += ": " + ", ".join([item.nodeid for item in items])
        return msg

    # trylast: split only the tests left after pytest's -k / -m / --deselect filtering.
    @staticmethod
    @pytest.hookimpl(trylast=True)
    def pytest_collection_modifyitems(config: _Config, items: list[_Item]) -> None:
        """Mutate the collection to consist of just items to be tested in this shard."""
        shard_id = config.getoption("shard_id")
        shard_total = config.getoption("num_shards")
        if shard_id >= shard_total:
            raise ValueError(
                f"shard_id = {shard_id} must be less than num_shards = {shard_total}"
            )

        items[:] = filter_items_by_shard(items, shard_id, shard_total)
