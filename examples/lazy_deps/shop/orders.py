"""Orders, which look up their customer only when asked."""

from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from shop.types import OrderId


def total(order_id: "OrderId") -> str:
    from shop import customers

    return "order {} for {}".format(order_id, customers.name_of(order_id))


def count_for(customer: str) -> int:
    return len(customer)
