"""Test Arrow row-shape handling without the optional native dependencies."""
import sys
import unittest
from types import SimpleNamespace
from unittest.mock import Mock, patch

from pyquarry.dataframe import DataFrame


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
