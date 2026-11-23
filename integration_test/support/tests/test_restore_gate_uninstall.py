from contextlib import redirect_stdout
import io
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import restore_gate_runner as gate

PKG = 'com.fentanest.mysafetyreport.restoregate'


class UninstallConfirmationTest(unittest.TestCase):
    def test_success_requires_user_zero_absence_and_prints_confirmation(self):
        with patch.object(gate.Device, 'call', return_value='Success') as call, \
                patch.object(gate.Device, 'shell', return_value=f'package:{PKG}.extra\npackage:android') as shell, \
                redirect_stdout(io.StringIO()) as output:
            self.assertEqual(gate.main(['uninstall', PKG]), 0)
            call.assert_called_once_with('uninstall', PKG)
            shell.assert_called_once_with('pm', 'list', 'packages', '--user', '0')
            self.assertIn('Success', output.getvalue())
            self.assertIn(f'UNINSTALL_CONFIRMED package={PKG} user=0', output.getvalue())

    def test_success_reply_without_confirmed_absence_is_failure(self):
        for listing in (f'package:android\npackage:{PKG}', 'Error: permission denied', ''):
            with self.subTest(listing=listing), \
                    patch.object(gate.Device, 'call', return_value='Success'), \
                    patch.object(gate.Device, 'shell', return_value=listing), \
                    redirect_stdout(io.StringIO()) as output:
                self.assertEqual(gate.main(['uninstall', PKG]), 2)
                self.assertNotIn('UNINSTALL_CONFIRMED', output.getvalue())

    def test_missing_success_reply_does_not_query_or_claim_absence(self):
        with patch.object(gate.Device, 'call', return_value='') as call, \
                patch.object(gate.Device, 'shell') as shell, redirect_stdout(io.StringIO()):
            self.assertEqual(gate.main(['uninstall', PKG]), 2)
            shell.assert_not_called()
            call.assert_called_once_with('uninstall', PKG)


if __name__ == '__main__':
    unittest.main()
