import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import restore_gate_install as install
import restore_gate_runner as runner


class Process:
    pid = 424242

    def __init__(self, output, timeline):
        self.output = output
        self.timeline = iter(timeline)
        self.now = 0
        self.io = (0, 0)

    def poll(self):
        self.now, self.io, text, code = next(self.timeline)
        self.output.write(text.encode())
        self.output.flush()
        return code


class InstallProgressTest(unittest.TestCase):
    def run_install(self, timeline):
        with tempfile.TemporaryFile(mode='w+b') as output:
            process = Process(output, timeline)
            reports = []
            with patch.object(install.time, 'monotonic', side_effect=lambda: process.now), \
                    patch.object(install.time, 'sleep'):
                result = install.wait_install(process, output, observe=lambda _: process.io,
                                              report=reports.append)
            return result, reports

    def test_active_wireless_install_exceeding_30_seconds_waits_for_success(self):
        result, reports = self.run_install([
            (0, (0, 0), 'Performing Streamed Install\n', None),
            (20, (100, 100), '', None), (40, (200, 200), '', None),
            (61.6, (300, 300), 'Success\n', 0)])
        self.assertEqual(result, 'Performing Streamed Install\nSuccess')
        self.assertFalse(any('NO_OBSERVABLE_PROGRESS' in r for r in reports))
        self.assertIn('elapsed=61.6s', reports[-1])

    def test_silent_installer_is_reported_separately_and_cannot_be_assumed_failed(self):
        result, reports = self.run_install([
            (0, (0, 0), '', None), (31, (0, 0), '', None),
            (62, (0, 0), '', None), (90, (10, 10), 'Success\n', 0)])
        self.assertEqual(result, 'Success')
        self.assertTrue(any('NO_OBSERVABLE_PROGRESS' in r for r in reports))
        self.assertTrue(any('remote installer progress unknown' in r for r in reports))
        self.assertTrue(any('ACTIVITY_RESUMED' in r for r in reports))

    def test_missing_activity_counters_are_explicitly_unknown_not_progress(self):
        _, reports = self.run_install([(0, None, '', None), (31, None, '', None),
                                       (62, None, 'Success\n', 0)])
        self.assertTrue(any('client_io=None' in r and 'NO_OBSERVABLE_PROGRESS' in r for r in reports))

    def test_install_entry_point_uses_result_waiter_instead_of_short_command_deadline(self):
        package = 'com.fentanest.mysafetyreport.restoregate'
        with patch.object(runner, 'apk_package', return_value=package), \
                patch.object(runner, 'install_apk', return_value='Success') as installer, \
                patch.object(runner.Device, 'call', side_effect=AssertionError('short-command deadline used')):
            self.assertEqual(runner.main(['install', '/fake/checked.apk', package]), 0)
            installer.assert_called_once()
            self.assertEqual(installer.call_args.args[2], '/fake/checked.apk')

    def test_failure_nonzero_exit_and_exit_without_success_cannot_pass(self):
        for text, code in [('Failure [INSTALL_FAILED_TEST]\n', 0),
                           ('Success\n', 1), ('Performing Streamed Install\n', 0)]:
            with self.subTest(text=text, code=code), self.assertRaises(ValueError):
                self.run_install([(61.6, (300, 300), text, code)])


if __name__ == '__main__':
    unittest.main()
