"""Customers, which count their orders only when asked."""


def name_of(order_id: int) -> str:
    return "customer-{}".format(order_id)


def orders_of(customer: str) -> int:
    from shop import orders

    return orders.count_for(customer)
