"""Both directions of the lazy cycle resolve in a test that depends on orders alone."""

import importlib.util
import unittest

from shop import customers, orders


class ShopTest(unittest.TestCase):
    def test_orders_reach_customers(self) -> None:
        self.assertEqual(orders.total(7), "order 7 for customer-7")

    def test_customers_reach_orders(self) -> None:
        self.assertEqual(customers.orders_of("ada"), 3)

    def test_type_deps_stay_out_of_the_run(self) -> None:
        self.assertIsNone(importlib.util.find_spec("shop.types"))


if __name__ == "__main__":
    unittest.main()
