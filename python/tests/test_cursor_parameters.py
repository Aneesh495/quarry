"""Verify that values are never silently discarded by the cursor."""
import sys
import unittest
from types import SimpleNamespace
from unittest.mock import Mock, patch

from pyquarry import Connection, Cursor
from pyquarry.dataframe import DataFrame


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

    def test_executemany_validates_reused_parameter_rows_as_yielded(self):
        def rows():
            row = [2]
            yield row
            row.clear()
            yield row

        with self.assertRaisesRegex(NotImplementedError, "parameter binding"):
            self.cursor.executemany("INSERT INTO items VALUES (1)", rows())
        self.bindings.lib.quarry_exec.assert_not_called()

    def test_executemany_drains_unparameterized_generator_before_dispatch(self):
        def rows():
            yield ()
            self.bindings.lib.quarry_exec.assert_not_called()
            yield ()

        result = self.cursor.executemany("INSERT INTO items VALUES (1)", rows())
        self.assertIs(result, self.cursor)
        self.assertEqual(self.bindings.lib.quarry_exec.call_count, 2)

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


class ClosedConnectionTest(unittest.TestCase):
    def test_closed_connection_never_creates_a_cursor_or_queries_native_code(self):
        bindings = Mock()
        bindings.lib.quarry_open.return_value = 42
        with patch("pyquarry.connection._get_bindings", return_value=bindings):
            connection = Connection()
        self.assertIsInstance(connection.cursor(), Cursor)
        connection.close()
        connection.close()
        for operation in (
            connection.cursor,
            lambda: connection.execute("SELECT id FROM items"),
            lambda: connection.vector_search("items", 0, [1.0], 1),
        ):
            with self.subTest(operation=operation), self.assertRaisesRegex(RuntimeError, "connection is closed"):
                operation()
        bindings.lib.quarry_close.assert_called_once_with(42)
        bindings.lib.quarry_prepare.assert_not_called()
        bindings.lib.quarry_vector_knn.assert_not_called()


class DictionaryRecordsTest(unittest.TestCase):
    def test_duplicate_result_labels_are_not_silently_overwritten(self):
        from pyquarry.dataframe import DataFrame, to_dict_records

        cursor = Mock()
        cursor.description = [("id",), ("id",)]
        cursor.fetchall.return_value = [(10, 20)]
        with self.assertRaisesRegex(ValueError, "duplicate column names"):
            DataFrame([(10, 20)], ["id", "id"]).to_dict()
        with self.assertRaisesRegex(ValueError, "duplicate column names"):
            to_dict_records(cursor)
        cursor.fetchall.assert_not_called()

    def test_record_conversion_rejects_inconsistent_row_width(self):
        from pyquarry.dataframe import DataFrame, to_dict_records

        columns = ["id", "value"]
        for row in ((10,), (10, 20, 30)):
            cursor = Mock()
            cursor.description = [(name,) for name in columns]
            cursor.fetchall.return_value = [(1, 2), row]
            with self.subTest(row=row):
                with self.assertRaisesRegex(ValueError, r"row 2 has .* expected 2"):
                    DataFrame([(1, 2), row], columns).to_dict()
                with self.assertRaisesRegex(ValueError, r"row 2 has .* expected 2"):
                    to_dict_records(cursor)

    def test_aliased_result_labels_preserve_both_values(self):
        from pyquarry.dataframe import DataFrame, to_dict_records

        columns = ["left_id", "right_id"]
        cursor = Mock()
        cursor.description = [(name,) for name in columns]
        cursor.fetchall.return_value = [(10, 20)]
        expected = [{"left_id": 10, "right_id": 20}]
        self.assertEqual(DataFrame([(10, 20)], columns).to_dict(), expected)
        self.assertEqual(to_dict_records(cursor), expected)


class ArrowConversionTest(unittest.TestCase):
    def test_rejects_ragged_results_before_materializing_columns(self):
        arrow = SimpleNamespace(array=Mock(), Table=Mock())
        with patch.dict(sys.modules, {"pyarrow": arrow}):
            for width, row in ((1, (30,)), (3, (30, 40, 50))):
                with self.subTest(width=width):
                    frame = DataFrame([(10, 20), row], ["id", "value"])
                    with self.assertRaisesRegex(ValueError, f"row 2 has {width} values; expected 2"):
                        frame.to_arrow()
        arrow.array.assert_not_called()
        arrow.Table.from_arrays.assert_not_called()

    def test_rectangular_frame_preserves_column_order_and_nulls(self):
        arrow = SimpleNamespace(array=list, Table=Mock())
        with patch.dict(sys.modules, {"pyarrow": arrow}):
            frame = DataFrame([(10, None), (20, 30)], ["id", "value"])
            result = frame.to_arrow()
        arrow.Table.from_arrays.assert_called_once_with([[10, 20], [None, 30]], names=["id", "value"])
        self.assertIs(result, arrow.Table.from_arrays.return_value)

# Deliberately use a fake library; this checks ownership and ordering without
# calling the native library after its database has been closed.
class ConnectionCursorOwnershipTest(unittest.TestCase):
    def test_failed_convenience_execute_retires_unreturned_cursor(self):
        bindings = Mock()
        bindings.lib.quarry_open.return_value = 42
        bindings.lib.quarry_prepare.return_value = None
        with patch("pyquarry.connection._get_bindings", return_value=bindings):
            connection = Connection()
        for _ in range(10):
            with self.assertRaisesRegex(RuntimeError, "preparation failed"):
                connection.execute("SELECT invalid")
        self.assertEqual(len(connection._cursors), 0)
        bindings.lib.quarry_prepare.return_value = 51
        bindings.lib.quarry_column_count.side_effect = RuntimeError("metadata failure")
        with self.assertRaisesRegex(RuntimeError, "metadata failure"):
            connection.execute("SELECT 1")
        self.assertEqual(len(connection._cursors), 0)
        bindings.lib.quarry_finalize.assert_called_once_with(51)
        connection.close()
        bindings.lib.quarry_close.assert_called_once_with(42)

    def test_connection_closes_outstanding_statements_before_database(self):
        bindings = Mock()
        bindings.lib.quarry_open.return_value = 42
        bindings.lib.quarry_prepare.side_effect = [11, 12]
        bindings.lib.quarry_column_count.return_value = 1
        with patch("pyquarry.connection._get_bindings", return_value=bindings):
            connection = Connection()
        first = connection.execute("SELECT 1")
        second = connection.execute("SELECT 2")
        first.close()
        connection.close()
        connection.close()
        second.close()
        self.assertEqual(bindings.lib.quarry_finalize.call_count, 2)
        names = [c[0] for c in bindings.lib.method_calls]
        self.assertLess(max(i for i, name in enumerate(names) if name == "quarry_finalize"),
                        names.index("quarry_close"))
        for operation in (second.fetchone, lambda: second.execute("SELECT 3")):
            with self.assertRaisesRegex(RuntimeError, "cursor is closed"):
                operation()
        bindings.lib.quarry_step.assert_not_called()


if __name__ == "__main__":
    unittest.main()
