"""Real host processes/signals, using an inert fake executable, never adb."""
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import Mock, patch

SCRIPT = Path(__file__).resolve().parents[1] / 'restore_gate_device.sh'
PKG = 'com.fentanest.mysafetyreport.restoregate'
sys.path.insert(0, str(SCRIPT.parent))
import restore_gate_runner as gate


class InstallSignalTest(unittest.TestCase):
    def test_signal_during_client_creation_cannot_bypass_owned_client_cleanup(self):
        client = Mock(pid=424242)
        polls = 0

        def poll():
            nonlocal polls
            polls += 1
            if polls > 3:
                raise AssertionError('test poll budget exceeded: installer did not observe cancellation')
            return None

        client.poll.side_effect = poll

        def create(*args, **kwargs):
            os.kill(os.getpid(), signal.SIGTERM)
            return client

        with patch.object(gate, 'apk_package', return_value=PKG), \
                patch('restore_gate_install.subprocess.Popen', side_effect=create), \
                patch('restore_gate_install.time.sleep'):
            self.assertEqual(gate.main(['install', '/fake/checked.apk', PKG]), 143)
        client.terminate.assert_called_once()
        client.wait.assert_called_once_with(timeout=5)

    def test_background_runner_signals_reap_only_the_owned_stopped_client(self):
        # One stopped client exercises the 5-second terminate->kill escalation;
        # the second, live client verifies normal interrupt cleanup immediately.
        for signum, stopped in ((signal.SIGTERM, True), (signal.SIGINT, False)):
            with self.subTest(signal=signum), tempfile.TemporaryDirectory() as temp:
                root = Path(temp)
                pidfile = root / 'client.pid'
                fake = root / 'fake-client'
                fake.write_text('#!' + sys.executable + '\n' +
                    'import os, signal, time\nfrom pathlib import Path\n' +
                    'Path(os.environ["PIDFILE"]).write_text(str(os.getpid()))\n' +
                    ('os.kill(os.getpid(), signal.SIGSTOP)\n' if stopped else '') +
                    'while True: time.sleep(60)\n')
                fake.chmod(0o755)
                inspector = root / 'inspector'
                inspector.write_text(f'#!/bin/sh\nprintf "%s\\n" {PKG}\n')
                inspector.chmod(0o755)
                apk = root / 'fake.apk'
                apk.touch()
                # Model a separate, unrelated adb server. It must survive.
                unrelated = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(120)'])
                process = subprocess.Popen(['bash', str(SCRIPT), 'install', str(apk), PKG],
                    env={**os.environ, 'ADB': str(fake), 'SR_GATE_APKANALYZER': str(inspector),
                         'PIDFILE': str(pidfile), 'SR_GATE_SERIAL': 'NO_DEVICE_STUB'},
                    stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                    text=True, start_new_session=True)
                owned_pid = None
                try:
                    limit = time.monotonic() + 30
                    while not pidfile.exists():
                        if process.poll() is not None:
                            self.fail(f'runner ended before readiness: {process.communicate()}')
                        if time.monotonic() > limit:
                            self.fail('fake client did not start')
                        time.sleep(.02)
                    owned_pid = int(pidfile.read_text())
                    process.send_signal(signum)
                    stdout, stderr = process.communicate(timeout=20)
                    self.assertEqual(process.returncode, 128 + signum, (stdout, stderr))
                    self.assertIn('INSTALL_CANCELLED', stderr)
                    self.assertFalse(Path(f'/proc/{owned_pid}').exists(), stderr)
                    self.assertIsNone(unrelated.poll())
                finally:
                    if process.poll() is None:
                        process.kill()
                        process.wait()
                    if owned_pid is not None and Path(f'/proc/{owned_pid}').exists():
                        os.kill(owned_pid, signal.SIGKILL)
                    unrelated.terminate()
                    unrelated.wait()


if __name__ == '__main__':
    unittest.main()
