"""Check the real Polars conversion with asymmetric square input."""
import unittest

from pyquarry.dataframe import DataFrame


class PolarsConversionTest(unittest.TestCase):
    def test_preserves_rows_in_square_result(self):
        result = DataFrame([(10, 101), (20, 202)], ["id", "value"]).to_polars()
        self.assertEqual(result.columns, ["id", "value"])
        self.assertEqual(result.rows(), [(10, 101), (20, 202)])

    def test_preserves_schema_of_empty_result(self):
        result = DataFrame([], ["id", "value"]).to_polars()
        self.assertEqual(result.columns, ["id", "value"])
        self.assertEqual(result.shape, (0, 2))


if __name__ == "__main__":
    unittest.main()
