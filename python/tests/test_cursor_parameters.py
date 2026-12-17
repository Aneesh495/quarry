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

    def test_failed_execution_retires_previous_result_metadata(self):
        self.bindings.lib.quarry_prepare.return_value = 99
        self.bindings.lib.quarry_column_count.return_value = 1
        self.cursor.execute("SELECT 1")
        self.assertIsNotNone(self.cursor.description)
        self.bindings.lib.quarry_prepare.return_value = None
        with self.assertRaisesRegex(RuntimeError, "preparation failed"):
            self.cursor.execute("SELECT invalid")
        self.assertIsNone(self.cursor.description)
        self.assertEqual(self.cursor.rowcount, -1)
        self.assertIsNone(self.cursor.fetchone())
        self.bindings.lib.quarry_finalize.assert_called_once_with(99)

    def test_closed_cursor_cannot_dispatch_or_read_even_without_an_active_query(self):
        self.cursor.close()
        self.cursor.close()
        for call in (
            lambda: self.cursor.execute("SELECT id FROM items"),
            lambda: self.cursor.executemany("SELECT id FROM items", []),
            self.cursor.fetchone,
            lambda: self.cursor.fetchmany(0),
            self.cursor.fetchall,
        ):
            with self.subTest(call=call), self.assertRaisesRegex(RuntimeError, "cursor is closed"):
                call()
        self.bindings.lib.quarry_prepare.assert_not_called()
        self.bindings.lib.quarry_step.assert_not_called()

    def test_empty_parameters_still_run_the_statement(self):
        self.cursor.execute("INSERT INTO items VALUES (1)", ())
        self.bindings.lib.quarry_exec.assert_called_once_with(
            1, b"INSERT INTO items VALUES (1)"
        )


if __name__ == "__main__":
    unittest.main()
