"""Check package metadata and library selection in the installed wheel."""
from importlib.metadata import metadata
import os
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from pyquarry.connection import _find_libquarry


class InstalledMetadataTest(unittest.TestCase):
    def test_distribution_describes_native_library_requirement(self):
        package = metadata("pyquarry")
        self.assertEqual(package["Description-Content-Type"],
                         "text/markdown")
        self.assertIn("# PyQuarry", package.get_payload())
        self.assertIn("libquarry", package.get_payload())


class InstalledLibraryPathTest(unittest.TestCase):
    def test_absolute_path_selects_separately_built_library(self):
        with TemporaryDirectory() as directory:
            library = Path(directory, "native engine.so")
            library.touch()  # Selection only: do not load this fixture.
            with patch.dict(os.environ, {"PYQUARRY_LIBRARY": str(library)}):
                self.assertEqual(_find_libquarry(), str(library))

    def test_missing_explicit_path_does_not_fall_back(self):
        with TemporaryDirectory() as directory:
            missing = str(Path(directory, "absent.so"))
            with patch.dict(os.environ, {"PYQUARRY_LIBRARY": missing}):
                with self.assertRaisesRegex(RuntimeError, "PYQUARRY_LIBRARY.*not a file"):
                    _find_libquarry()

    def test_relative_and_empty_paths_are_rejected(self):
        for value in ("./libquarry.so", ""):
            with self.subTest(value=value), patch.dict(os.environ, {"PYQUARRY_LIBRARY": value}):
                with self.assertRaisesRegex(RuntimeError, "PYQUARRY_LIBRARY.*absolute"):
                    _find_libquarry()


if __name__ == "__main__":
    unittest.main()
