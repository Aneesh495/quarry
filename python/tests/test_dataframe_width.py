import sys
import types
import unittest
from unittest.mock import patch

from pyquarry.dataframe import DataFrame


class FrameWidthTests(unittest.TestCase):
    def test_ragged_rows_rejected_before_backend_conversion(self):
        for method, module in (("to_pandas","pandas"),("to_polars","polars")):
            calls=[]
            fake=types.SimpleNamespace(DataFrame=lambda *a,**kw: calls.append((a,kw)))
            with patch.dict(sys.modules,{module:fake}):
                for rows in ([(1,)],[(1,2),(3,4,5)]):
                    with self.subTest(method=method,rows=rows),self.assertRaisesRegex(ValueError,"expected 2"):
                        getattr(DataFrame(rows,["x","y"]),method)()
            self.assertEqual(calls,[])

    def test_valid_pandas_duplicate_labels_and_order(self):
        result=DataFrame([(1,2),(3,4)],["x","x"]).to_pandas()
        self.assertEqual(list(result.columns),["x","x"])
        self.assertEqual(result.values.tolist(),[[1,2],[3,4]])
