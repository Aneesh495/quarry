"""
Unit test suite for the Quarry Python SDK.
"""

import os
import sys
import unittest
from unittest.mock import patch
from pyquarry.connection import _find_libquarry
from pyquarry import connect

class TestPyQuarry(unittest.TestCase):
    def test_native_library_suffix_matches_platform(self):
        with patch.dict(os.environ, {}, clear=True):
            suffix = '.dylib' if sys.platform == 'darwin' else '.so'
            self.assertTrue(_find_libquarry().endswith(suffix))
            self.assertTrue(os.path.isfile(_find_libquarry()))
        # A stale differently named library must not override the host format.
        with patch.dict(os.environ, {}, clear=True), patch('os.path.isfile', return_value=True):
            with patch('sys.platform', 'linux'):
                self.assertTrue(_find_libquarry().endswith('.so'))
            with patch('sys.platform', 'darwin'):
                self.assertTrue(_find_libquarry().endswith('.dylib'))

    def test_connection_and_ddl(self):
        conn = connect(":memory:")
        self.assertIsNotNone(conn)

        # Create table
        cur = conn.execute("CREATE TABLE metrics (id INT, latency DOUBLE);")
        self.assertIsNotNone(cur)

        # Empty vector search test
        results = conn.vector_search("metrics", 1, [1.0, 0.0, 0.0, 0.0], 5)
        self.assertEqual(len(results), 0)

        conn.close()

if __name__ == "__main__":
    unittest.main()
