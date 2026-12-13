"""Verify that values are never silently discarded by the cursor."""
import unittest
from unittest.mock import Mock

from pyquarry import Cursor


class CursorParameterTest(unittest.TestCase):
    def setUp(self):
        self.bindings = Mock()
        self.bindings.lib.quarry_exec.return_value = 0
        self.cursor = Cursor(1, self.bindings)

    def test_execute_does_not_dispatch_when_values_cannot_be_bound(self):
        with self.assertRaisesRegex(NotImplementedError, "parameter binding"):
            self.cursor.execute("INSERT INTO items VALUES (1)", (2,))
        self.bindings.lib.quarry_exec.assert_not_called()

    def test_executemany_checks_entire_batch_before_dispatch(self):
        with self.assertRaisesRegex(NotImplementedError, "parameter binding"):
            self.cursor.executemany("INSERT INTO items VALUES (1)", [(), (2,)])
        self.bindings.lib.quarry_exec.assert_not_called()

    def test_empty_parameters_still_run_the_statement(self):
        self.cursor.execute("INSERT INTO items VALUES (1)", ())
        self.bindings.lib.quarry_exec.assert_called_once_with(
            1, b"INSERT INTO items VALUES (1)"
        )


if __name__ == "__main__":
    unittest.main()
