"""Check the project description in the installed wheel, not the checkout."""
from importlib.metadata import metadata
import unittest


class InstalledMetadataTest(unittest.TestCase):
    def test_distribution_describes_native_library_requirement(self):
        package = metadata("pyquarry")
        self.assertEqual(package["Description-Content-Type"],
                         "text/markdown")
        self.assertIn("# PyQuarry", package.get_payload())
        self.assertIn("libquarry", package.get_payload())


if __name__ == "__main__":
    unittest.main()
