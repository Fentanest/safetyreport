import itertools
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

SUPPORT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SUPPORT))
import restore_gate_runner as gate

PKG = 'com.fentanest.mysafetyreport.restoregate'
REQUEST = {'run': 'a' * 32, 'phase': 'suite'}


def line(event='start', pid=777, request=REQUEST, **extra):
    return '11-13 12:34:56.123 %5d %5d I flutter : SR_GATE %s' % (
        pid, pid, json.dumps({**request, 'pid': pid, 'event': event, **extra}))


class LogContractTest(unittest.TestCase):
    def test_success_needs_same_nonce_phase_and_target_process(self):
        for request, pid in (({**REQUEST, 'run': 'b' * 32}, 777),
                             ({**REQUEST, 'phase': 'trace'}, 777), (REQUEST, 888)):
            body = line() + '\n' + line('done', pid, request)
            self.assertEqual(gate.classify(body, REQUEST, {777}, set())[0], 'waiting')
        self.assertEqual(gate.classify(line() + '\n' + line('done'), REQUEST, {777}, set())[0], 'done')
        self.assertEqual(gate.classify(line('done'), REQUEST, {777}, set())[0], 'waiting')

    def test_failure_wins_over_other_process_or_own_success(self):
        for body in (line() + '\n' + line('failed') + '\n' + line('done', 888),
                     line() + '\n' + line('done') + '\n' + line('failed'),
                     line() + '\n' + line('log', message='FAIL data lost')):
            self.assertEqual(gate.classify(body, REQUEST, {777}, set())[0], 'failed')

    def test_forged_pid_and_bare_flutter_success_cannot_pass(self):
        body = line() + '\nAll tests passed!\n' + line('done').replace('"pid": 777', '"pid": 888')
        self.assertEqual(gate.classify(body, REQUEST, {777}, set())[0], 'waiting')

    def test_kill_requires_checkpoint_and_actual_death(self):
        request = {**REQUEST, 'phase': 'kill:after-copy:exchange-good:1'}
        marker = {**request, 'pid': 777, 'point': 'after-copy', 'path': '/db.exchange-good-x', 'nth': 1}
        event = {**request, 'pid': 777, 'event': 'kill-reached', 'marker': marker}
        body = line(request=request) + '\n' + line('kill-reached', request=request, marker=marker)
        self.assertEqual(gate.classify(body, request, {777}, set())[0], 'waiting')
        self.assertEqual(gate.classify(line(request=request), request, {777}, {777})[0], 'failed')
        self.assertEqual(gate.classify(body, request, {777}, {777})[0], 'killed')
        self.assertEqual(gate.validate_kill(marker, request, event), marker)
        for change in ({'run': 'old'}, {'phase': 'kill:other:exchange-good:1'}, {'pid': 888},
                       {'point': 'other'}, {'nth': 2}, {'path': '/wrong-file'}):
            with self.assertRaises(ValueError):
                gate.validate_kill({**marker, **change}, request, event)
        self.assertEqual(gate.classify(line(request=request) + '\n' + line('done', request=request), request, {777}, set())[0], 'failed')


class FakeDevice:
    package = PKG
    serial = 'NO_DEVICE_STUB'

    def __init__(self, mode):
        self.mode = mode
        self.files = {}
        self.stops = 0
        self.probes = 0

    def require_screen_awake(self):
        return None

    def stop(self):
        self.stops += 1

    def private_read(self, name):
        return json.dumps(self.files[name])

    def private_write(self, name, value):
        self.files[name] = value

    def shell(self, *args, **kwargs):
        request = self.files.get('sr_gate_request.json', REQUEST)
        if args[0] == 'pm':
            return 'Success'
        if args[0] == 'date':
            return '11-13 12:34:56.000'
        if args[0] == 'pidof':
            return '777'
        if args[0] == 'sh':
            self.probes += 1
            return 'dead' if self.mode == 'killed' else 'alive'
        if args[0] == 'logcat':
            start = line(request=request)
            if self.mode == 'timeout':
                return start
            if self.mode in ('killed', 'survived'):
                marker = {**request, 'pid': 777, 'point': 'after-copy', 'path': '/db.exchange-good-x', 'nth': 1}
                self.files['sr_gate_killed'] = marker
                return start + '\n' + line('kill-reached', request=request, marker=marker)
            if self.mode == 'foreign':
                return start + '\n' + line('failed', request=request) + '\n' + line('done', 888, request)
            return start + '\n' + line('done', request=request)
        return ''


class RaceDevice(FakeDevice):
    def __init__(self, has_checkpoint):
        super().__init__('survived')
        self.has_checkpoint = has_checkpoint
        self.alive = True
        self.reads = 0

    def shell(self, *args, **kwargs):
        if args[0] == 'sh':
            return 'alive' if self.alive else 'dead'
        if args[0] == 'logcat':
            self.reads += 1
            request = self.files['sr_gate_request.json']
            snapshot = line(request=request)
            if self.reads == 1:
                # Snapshot was taken, THEN the app writes its checkpoint and dies.
                self.alive = False
                return snapshot
            if self.has_checkpoint:
                marker = {**request, 'pid': 777, 'point': 'after-copy', 'path': '/db.exchange-good-x', 'nth': 1}
                self.files['sr_gate_killed'] = marker
                snapshot += '\n' + line('kill-reached', request=request, marker=marker)
            return snapshot
        return super().shell(*args, **kwargs)


class ScreenDevice(FakeDevice):
    require_screen_awake = gate.Device.require_screen_awake

    def __init__(self, powers):
        super().__init__('timeout')
        self.powers = iter(powers)
        self.commands = []

    def shell(self, *args, **kwargs):
        self.commands.append(args[0])
        if args[0] == 'dumpsys':
            state = next(self.powers)
            return '' if state == 'missing' else f'  mWakefulness={state}\n'
        return super().shell(*args, **kwargs)


class RunnerContractTest(unittest.TestCase):
    def setUp(self):
        # Timeout cases advance virtual time; CI load and filesystem speed must
        # not consume a 10ms wall-clock budget before the first poll.
        state = tempfile.TemporaryDirectory()
        self.addCleanup(state.cleanup)
        environment = patch.dict(os.environ, {'XDG_STATE_HOME': state.name})
        environment.start()
        self.addCleanup(environment.stop)
        clock = patch.object(gate.time, 'monotonic', side_effect=itertools.count(step=0.001))
        clock.start()
        self.addCleanup(clock.stop)
        sleep = patch.object(gate.time, 'sleep')
        sleep.start()
        self.addCleanup(sleep.stop)

    def test_done_failed_timeout_propagate_exit_status(self):
        for mode, code in (('done', 0), ('foreign', 1), ('timeout', 1)):
            with tempfile.TemporaryDirectory() as out:
                self.assertEqual(gate.run_phase(FakeDevice(mode), 'suite', out, 0.01, True), code)

    def test_only_observed_death_writes_receipt_and_cleanup_is_not_evidence(self):
        for mode, code in (('killed', 0), ('survived', 1)):
            with tempfile.TemporaryDirectory() as out:
                device = FakeDevice(mode)
                self.assertEqual(gate.run_phase(device, 'kill:after-copy:exchange-good:1', out, 0.01, True), code)
                self.assertEqual((Path(out) / f'kill-{PKG}.json').exists(), mode == 'killed')
                self.assertGreater(device.probes, 0)
                self.assertEqual(device.stops, 2)

    def test_verify_requires_receipt_before_touching_device(self):
        with tempfile.TemporaryDirectory() as out:
            device = FakeDevice('done')
            with self.assertRaises(FileNotFoundError):
                gate.run_phase(device, 'verify', out, 1, False)
            self.assertEqual(device.stops, 0)

    def test_successful_verify_consumes_receipt_and_rejects_reuse_before_device_access(self):
        with tempfile.TemporaryDirectory() as out:
            receipt = Path(out) / f'kill-{PKG}.json'
            self.assertEqual(gate.run_phase(FakeDevice('killed'),
                'kill:after-copy:exchange-good:1', out, 1, True), 0)
            self.assertTrue(receipt.is_file())

            device = FakeDevice('done')
            self.assertEqual(gate.run_phase(device, 'verify', out, 1, False), 0)
            # Exercise the second verify itself as well as the file lifecycle:
            # it must reject the consumed evidence before any device method.
            with patch.object(device, 'stop', wraps=device.stop) as stop, \
                    patch.object(device, 'private_write', wraps=device.private_write) as write, \
                    patch.object(device, 'private_read', wraps=device.private_read) as read, \
                    patch.object(device, 'shell', wraps=device.shell) as shell:
                with self.assertRaises(FileNotFoundError):
                    gate.run_phase(device, 'verify', out, 1, False)
                for method in (stop, write, read, shell):
                    method.assert_not_called()
            self.assertFalse(receipt.exists())

    def test_restored_receipt_copy_is_rejected_even_in_a_new_output_folder(self):
        with tempfile.TemporaryDirectory() as out:
            receipt = Path(out) / f'kill-{PKG}.json'
            self.assertEqual(gate.run_phase(FakeDevice('killed'),
                'kill:after-copy:exchange-good:1', out, 1, True), 0)
            saved = receipt.read_bytes()
            self.assertEqual(gate.run_phase(FakeDevice('done'), 'verify', out, 1, False), 0)
            # Restoring the same receipt, including under a new result folder,
            # cannot undo the host's durable consumption record.
            for folder in (Path(out), Path(out) / 'restored-copy'):
                folder.mkdir(exist_ok=True)
                (folder / receipt.name).write_bytes(saved)
                device = FakeDevice('done')
                with patch.object(device, 'require_screen_awake', wraps=device.require_screen_awake) as screen, \
                        patch.object(device, 'stop', wraps=device.stop) as stop, \
                        patch.object(device, 'private_write', wraps=device.private_write) as write, \
                        patch.object(device, 'private_read', wraps=device.private_read) as read, \
                        patch.object(device, 'shell', wraps=device.shell) as shell:
                    with self.assertRaisesRegex(ValueError, 'already consumed'):
                        gate.run_phase(device, 'verify', folder, 1, False)
                    for method in (screen, stop, write, read, shell):
                        method.assert_not_called()

    def test_death_between_first_log_dump_and_proc_check_requires_fresh_logs(self):
        for has_checkpoint in (True, False):
            with self.subTest(checkpoint=has_checkpoint), tempfile.TemporaryDirectory() as out:
                device = RaceDevice(has_checkpoint)
                code = gate.run_phase(device, 'kill:after-copy:exchange-good:1', out, 1, True)
                self.assertEqual(code, 0 if has_checkpoint else 1)
                self.assertEqual((Path(out) / f'kill-{PKG}.json').exists(), has_checkpoint)
                self.assertGreaterEqual(device.reads, 2)

    def test_screen_off_is_reported_before_start_and_during_execution(self):
        for powers, expected, started in ((['Dozing'], 'screen-off', False),
                (['Awake', 'Awake', 'Asleep'], 'screen-off', True),
                (['missing'], 'screen-unknown', False)):
            with self.subTest(powers=powers), tempfile.TemporaryDirectory() as out:
                device = ScreenDevice(powers)
                self.assertEqual(gate.run_phase(device, 'suite', out, 1, True), 1)
                result = json.loads(next(Path(out).glob('*.log')).read_text().splitlines()[0])
                self.assertEqual(result['status'], expected)
                self.assertIn('screen must remain Awake', result['reason'])
                self.assertEqual('am' in device.commands, started)
                self.assertEqual(device.stops, 1 if started else 0)
                self.assertNotIn('input', device.commands)
                self.assertNotIn('settings', device.commands)

    def test_invalid_phase_or_clear_contract_never_touches_device(self):
        for phase, clear in [('suite;bad', True), ('kill:x:y:0', True), ('verify', True), ('suite', False)]:
            device = FakeDevice('done')
            with self.assertRaises(ValueError):
                gate.run_phase(device, phase, '/not-used', 1, clear)
            self.assertEqual(device.stops, 0)


if __name__ == '__main__':
    unittest.main()
