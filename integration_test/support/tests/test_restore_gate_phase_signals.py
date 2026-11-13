"""Owned-host-client cancellation for run/collect; no real Android tooling."""
import json
import hashlib
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / 'restore_gate_device.sh'
PKG = 'com.fentanest.mysafetyreport.restoregate'
sys.path.insert(0, str(SCRIPT.parent))
from restore_gate_install import run_owned_command
FAKE = r'''
import json, os, sys, time
from pathlib import Path
command = sys.argv[-1]
with open(os.environ['CALLS'], 'a') as log:
    log.write(command + '\n')
if os.environ['BLOCK'] in command:
    Path(os.environ['PIDFILE']).write_text(str(os.getpid()))
    while True: time.sleep(60)
elif 'dumpsys power' in command:
    print('mWakefulness=Awake')
elif 'cat > files/sr_gate_request.json' in command:
    Path(os.environ['REQUEST']).write_text(sys.stdin.read())
elif 'cat files/sr_gate_request.json' in command:
    print(Path(os.environ['REQUEST']).read_text())
elif 'pm clear' in command:
    print('Success')
elif 'date ' in command:
    print('11-13 12:34:56.000')
elif 'then echo running' in command:
    print('stopped')
'''


class PhaseSignalTest(unittest.TestCase):
    def test_run_and_collect_sigterm_reap_client_preserve_nonfinal_evidence(self):
        for command in ('run', 'collect'):
            with self.subTest(command=command), tempfile.TemporaryDirectory() as temp:
                root = Path(temp)
                fake = root / 'inert-client'
                fake.write_text('#!' + sys.executable + '\n' + FAKE)
                fake.chmod(0o755)
                pidfile = root / 'client.pid'
                output = root / 'results'
                args = (['run', PKG, 'suite', str(output), '900', '--clear'] if command == 'run'
                        else ['collect', PKG, 'a' * 32, 'suite', str(output), '--stop'])
                env = {**os.environ, 'ADB': str(fake), 'SR_GATE_SERIAL': 'NO_DEVICE_STUB',
                       'BLOCK': 'am start' if command == 'run' else 'logcat',
                       'PIDFILE': str(pidfile), 'CALLS': str(root / 'calls'),
                       'REQUEST': str(root / 'request.json')}
                unrelated = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(120)'])
                runner = subprocess.Popen(['bash', str(SCRIPT), *args], env=env,
                    stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                    text=True, start_new_session=True)
                owned_pid = None
                try:
                    limit = time.monotonic() + 30
                    while not pidfile.exists():
                        if runner.poll() is not None:
                            self.fail(f'runner ended before fake readiness: {runner.communicate()}')
                        if time.monotonic() > limit:
                            self.fail('owned fake client was not created')
                        time.sleep(.02)
                    owned_pid = int(pidfile.read_text())
                    runner.send_signal(signal.SIGTERM)
                    stdout, stderr = runner.communicate(timeout=20)
                    self.assertEqual(runner.returncode, 143, (stdout, stderr))
                    self.assertIn('RUNNER_CANCELLED', stderr)
                    self.assertFalse(Path(f'/proc/{owned_pid}').exists())
                    self.assertIsNone(unrelated.poll())
                    if command == 'run':
                        header = json.loads(next(output.glob('*.log')).read_text().splitlines()[0])
                        self.assertEqual(header['status'], 'cancelled')
                        cleanup = json.loads(next(output.glob('*.cleanup.json')).read_text())
                        self.assertTrue(cleanup['app_may_continue'])
                        self.assertIn('collect', cleanup['collect_command'])
                    else:
                        self.assertFalse(list(output.glob('collected-*.json')))
                        partial = json.loads(next(output.glob('collection-cancelled-*.json')).read_text())
                        self.assertFalse(partial['collection_complete'])
                    # No new adb command is spawned after cancellation to perform
                    # cleanup; the existing child's final command stays last.
                    self.assertIn(env['BLOCK'], (root / 'calls').read_text().splitlines()[-1])
                finally:
                    if runner.poll() is None:
                        runner.kill()
                        runner.wait()
                    if owned_pid is not None and Path(f'/proc/{owned_pid}').exists():
                        os.kill(owned_pid, signal.SIGKILL)
                    unrelated.terminate()
                    unrelated.wait()


class OwnedCommandContractTest(unittest.TestCase):
    def test_input_survives_communicate_poll_timeouts_without_loss(self):
        payload = 'synthetic-input-' * 40000
        program = ('import sys,time,hashlib; time.sleep(.4); data=sys.stdin.read(); '
                   'print(len(data), hashlib.sha256(data.encode()).hexdigest())')
        reply = run_owned_command([sys.executable, '-c', program], input=payload)
        self.assertEqual(reply, f'{len(payload)} {hashlib.sha256(payload.encode()).hexdigest()}')

    def test_utf8_and_empty_input_have_exact_bytes_and_eof(self):
        program = ('import sys,time,hashlib; time.sleep(.4); data=sys.stdin.buffer.read(); '
                   'print(len(data),hashlib.sha256(data).hexdigest()); '
                   'sys.stderr.write("진단\\n"); raise SystemExit(7)')
        for payload in ('', '한글🙂\n' * 40000):
            with self.subTest(empty=not payload), self.assertRaises(subprocess.CalledProcessError) as caught:
                run_owned_command([sys.executable, '-c', program], input=payload)
            encoded = payload.encode('utf-8')
            self.assertEqual(caught.exception.output.strip(),
                f'{len(encoded)} {hashlib.sha256(encoded).hexdigest()}')
            self.assertEqual(caught.exception.stderr, '진단\n')
            self.assertEqual(caught.exception.returncode, 7)

    def test_short_command_nonzero_check_contract_is_preserved(self):
        command = [sys.executable, '-c', 'print("absent"); raise SystemExit(1)']
        self.assertEqual(run_owned_command(command, check=False), 'absent')
        with self.assertRaises(subprocess.CalledProcessError) as caught:
            run_owned_command(command)
        self.assertEqual(caught.exception.returncode, 1)


if __name__ == '__main__':
    unittest.main()
