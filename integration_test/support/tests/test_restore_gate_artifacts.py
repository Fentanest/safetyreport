import itertools
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import restore_gate_runner as gate
from test_restore_gate_runner import FakeDevice, ScreenDevice, PKG, line
from restore_gate_artifacts import backup_filename


class LatePublish(ScreenDevice):
    def __init__(self):
        super().__init__(['Awake', 'Awake', 'Asleep'])
        self.dumps = 0

    def shell(self, *args, **kwargs):
        if args[0] == 'logcat':
            self.dumps += 1
            request = self.files['sr_gate_request.json']
            body = line(request=request)
            if self.dumps > 1:
                body += '\n' + line('backup-published', request=request,
                                    filename=backup_filename(request['run']))
                body += '\n' + line('backup-published', request={**request, 'run': 'b' * 32},
                                    filename='someone-elses-backup.db')
            return body
        return super().shell(*args, **kwargs)


class LateTimeout(FakeDevice):
    def __init__(self):
        super().__init__('timeout')

    def shell(self, *args, **kwargs):
        if args[0] == 'logcat' and self.stops == 2:
            request = self.files['sr_gate_request.json']
            return line(request=request) + '\n' + line('backup-published', request=request,
                filename=backup_filename(request['run'])) + '\n' + line('done', request=request)
        return super().shell(*args, **kwargs)


class Collector(FakeDevice):
    def __init__(self, run):
        super().__init__('done')
        self.run = run
        self.commands = []

    def shell(self, *args, **kwargs):
        self.commands.append(args)
        if args[0] == 'sh':
            return 'stopped'
        if args[0] == 'pidof':
            return ''
        if args[0] == 'ls':
            name = backup_filename(self.run)
            return '\n'.join([name, name[:-3] + ' (1).db', backup_filename('b' * 32), 'backup_data_1234.db'])
        if args[0] == 'logcat':
            request = {'run': self.run, 'phase': 'suite'}
            return f'Start proc 777:{PKG}/u0a123\n' + line('backup-published', request=request,
                                                       filename=backup_filename(self.run))
        return super().shell(*args, **kwargs)


class ArtifactRecoveryTest(unittest.TestCase):
    def test_screen_off_saves_late_publication_and_recovery_command(self):
        with tempfile.TemporaryDirectory() as out, \
                patch.object(gate.time, 'monotonic', side_effect=itertools.count(step=.001)):
            device = LatePublish()
            self.assertEqual(gate.run_phase(device, 'suite', out, 1, True), 1)
            cleanup = json.loads(next(Path(out).glob('*.cleanup.json')).read_text())
            request = device.files['sr_gate_request.json']
            self.assertTrue(cleanup['app_may_continue'])
            self.assertEqual(cleanup['expected_filename'], backup_filename(request['run']))
            self.assertEqual(cleanup['published'], [backup_filename(request['run'])])
            self.assertIn(request['run'], cleanup['collect_command'])
            self.assertIn('--stop', cleanup['collect_command'])

    def test_timeout_cleanup_does_not_turn_late_success_into_a_pass(self):
        with tempfile.TemporaryDirectory() as out, \
                patch.object(gate.time, 'monotonic', side_effect=itertools.count(step=.001)), \
                patch.object(gate.time, 'sleep'):
            device = LateTimeout()
            self.assertEqual(gate.run_phase(device, 'suite', out, .003, True), 1)
            cleanup = json.loads(next(Path(out).glob('*.cleanup.json')).read_text())
            self.assertFalse(cleanup['app_may_continue'])
            self.assertEqual(cleanup['published'], [cleanup['expected_filename']])
            header = json.loads(next(Path(out).glob('*.log')).read_text().splitlines()[0])
            self.assertEqual(header['status'], 'timeout')

    def test_collect_stops_only_test_app_and_finds_only_requested_run_files(self):
        with tempfile.TemporaryDirectory() as out:
            device = Collector('a' * 32)
            self.assertEqual(gate.collect_run(device, device.run, 'suite', out, True), 0)
            result = json.loads(next(Path(out).glob('collected-*.json')).read_text())
            self.assertFalse(result['app_may_continue'])
            self.assertEqual(result['published'], [backup_filename(device.run)])
            self.assertEqual(len(result['files_seen']), 2)
            self.assertTrue(all(device.run in name for name in result['files_seen']))
            self.assertEqual(device.stops, 1)

    def test_collect_cannot_claim_final_collection_when_stop_was_not_confirmed(self):
        for response in ('running', ''):
            with self.subTest(response=response), tempfile.TemporaryDirectory() as out:
                device = Collector('a' * 32)
                original = device.shell

                def reply(*args, **kwargs):
                    return response if args[0] == 'sh' else original(*args, **kwargs)

                with patch.object(device, 'shell', side_effect=reply):
                    with self.assertRaisesRegex(ValueError, 'did not stop'):
                        gate.collect_run(device, device.run, 'suite', out, True)
                self.assertFalse(list(Path(out).glob('collected-*.json')))
                self.assertFalse(any(cmd[0] in ('logcat', 'ls') for cmd in device.commands))

    def test_invalid_nonce_or_phase_is_rejected_before_device_access(self):
        device = Collector('a' * 32)
        for run, phase in [('../bad', 'suite'), ('a' * 32, 'suite;bad')]:
            with self.assertRaises(ValueError):
                gate.collect_run(device, run, phase, '/not-used', True)
        self.assertEqual(device.commands, [])
        self.assertEqual(device.stops, 0)


if __name__ == '__main__':
    unittest.main()
