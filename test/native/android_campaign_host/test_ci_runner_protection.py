"""Run the mobile runner protection suite from verify's host-scripts step."""

from pathlib import Path
import sys
import unittest

if __name__ == "__main__":
    test_dir = Path(__file__).resolve().parents[3] / "tool" / "ci_runner"
    suite = unittest.defaultTestLoader.discover(str(test_dir), pattern="test_protection.py")
    result = unittest.TextTestRunner().run(suite)
    sys.exit(not result.wasSuccessful() or result.testsRun == 0)
