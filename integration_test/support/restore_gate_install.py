"""Wait for adb's installation result, separately reporting observable activity."""
from contextlib import contextmanager, ExitStack
import os
import signal
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time

# This is an observation cadence, NOT a total-install deadline or a verdict.
# Reuse the short-command 30s response window to report silent client periods;
# a silent remote package manager may still be working and must not fail on it.
INSTALL_SILENCE_NOTICE_SECONDS = 30


class InstallInterrupted(BaseException):
    def __init__(self, signum):
        self.signum = signum


class InstallCancellation:
    def __init__(self):
        self.signum = None

    def check(self):
        if self.signum is not None:
            raise InstallInterrupted(self.signum)


@contextmanager
def install_signal_handlers():
    # Background shells may inherit SIGINT ignored. Both explicit signals are
    # handled here so termination always unwinds the owned client's cleanup.
    signals = (signal.SIGINT, signal.SIGTERM)
    previous = {sig: signal.getsignal(sig) for sig in signals}
    cancellation = InstallCancellation()

    def interrupted(signum, frame):
        # Further cancellation must not interrupt terminate/wait/kill/reap.
        for sig in signals:
            signal.signal(sig, signal.SIG_IGN)
        # Defer raising until Popen has returned and the client is owned by the
        # cleanup block. A signal during process creation must not orphan it.
        cancellation.signum = signum

    try:
        for sig in signals:
            signal.signal(sig, interrupted)
        yield cancellation
    finally:
        for sig, handler in previous.items():
            signal.signal(sig, handler)


def client_io(pid):
    try:
        fields = dict(line.split(':', 1) for line in Path(f'/proc/{pid}/io').read_text().splitlines())
        return int(fields['rchar']), int(fields['wchar'])
    except (OSError, KeyError, ValueError):
        return None  # not evidence of activity or of a stopped installation


def wait_install(process, output, *, observe=client_io, report=None, cancellation=None):
    if report is None:
        report = lambda text: print(text, file=sys.stderr, flush=True)
    start = last_activity = last_notice = time.monotonic()
    previous = None
    position = 0
    body = ''
    report('INSTALL_WAITING_RESULT: no total deadline; waiting for adb Success/Failure')
    while True:
        if cancellation is not None:
            cancellation.check()
        code = process.poll()
        chunks = []
        while True:
            part = os.pread(output.fileno(), 65536, position)
            position += len(part)
            chunks.append(part)
            if len(part) < 65536:
                break
        chunk = b''.join(chunks).decode('utf-8', errors='replace')
        body += chunk
        activity = observe(process.pid)
        now = time.monotonic()
        if chunk or (activity is not None and previous is not None and activity != previous):
            if last_notice > last_activity:
                report(f'INSTALL_ACTIVITY_RESUMED: elapsed={now-start:.1f}s client_io={activity}')
            last_activity = now
        if activity is not None:
            previous = activity
        if cancellation is not None:
            cancellation.check()
        if code is not None:
            # Exit 0 without a terminal Success is not an installed APK.
            if code != 0 or re.search(r'^Failure\b', body, re.M):
                raise ValueError(f'adb installation failed (exit={code}): {body.strip()}')
            if not re.search(r'^Success\s*$', body, re.M):
                raise ValueError(f'adb exited without installation Success: {body.strip()}')
            report(f'INSTALL_SUCCESS: elapsed={now-start:.1f}s client_io={activity}')
            return body.strip()
        if now - max(last_activity, last_notice) >= INSTALL_SILENCE_NOTICE_SECONDS:
            report(f'INSTALL_NO_OBSERVABLE_PROGRESS: silent={now-last_activity:.1f}s '
                   f'elapsed={now-start:.1f}s client_io={activity}; '
                   'remote installer progress unknown; awaiting Success/Failure, Ctrl-C cancels')
            last_notice = now
        time.sleep(0.5)


def install(adb, serial, apk, *, cancellation=None):
    # A file avoids pipe back-pressure while observing a long wireless transfer.
    if cancellation is not None:
        cancellation.check()
    with tempfile.TemporaryFile(mode='w+b') as output:
        process = subprocess.Popen([adb, '-s', serial, 'install', '-r', '-t',
                                    str(Path(apk).resolve())], stdin=subprocess.DEVNULL,
                                   stdout=output, stderr=subprocess.STDOUT)
        try:
            print(f'INSTALL_CLIENT runner_pid={os.getpid()} client_pid={process.pid}', file=sys.stderr, flush=True)
            return wait_install(process, output, cancellation=cancellation)
        except BaseException:
            # Only the client we spawned; never stop the shared adb server.
            reap_owned_client(process)
            raise


def reap_owned_client(process):
    """Reap this Popen child only; never signal an adb server/process group."""
    try:
        if process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
    finally:
        for name in ('stdin', 'stdout', 'stderr'):
            pipe = getattr(process, name, None)
            if pipe is not None:
                try:
                    pipe.close()
                except BrokenPipeError:
                    pass  # expected only when closing input to the reaped child


def run_owned_command(args, *, input=None, check=True, timeout=30, cancellation=None):
    """Short adb command with cancellable communicate and its existing deadline."""
    if cancellation is not None:
        cancellation.check()
    with ExitStack() as resources:
        stdin = subprocess.DEVNULL
        if input is not None:
            # CPython 3.12 does not resume a timed-out communicate(stdin_data)
            # write when retried with None. Retrying with the same input is not
            # portable either. Give this child a complete, private UTF-8 source
            # instead: stdin EOF is independent of communicate's retry state.
            stdin = resources.enter_context(tempfile.TemporaryFile())
            stdin.write(input.encode('utf-8'))
            stdin.seek(0)
        if cancellation is not None:
            cancellation.check()
        process = subprocess.Popen(args, stdin=stdin, stdout=subprocess.PIPE,
                                   stderr=subprocess.PIPE, text=True, encoding='utf-8')
        try:
            deadline = time.monotonic() + timeout
            while True:
                if cancellation is not None:
                    cancellation.check()
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise subprocess.TimeoutExpired(args, timeout)
                try:
                    # Only output is polled; input ownership and byte delivery
                    # no longer depend on version-specific communicate retries.
                    stdout, stderr = process.communicate(timeout=min(.25, remaining))
                except subprocess.TimeoutExpired:
                    continue
                if cancellation is not None:
                    cancellation.check()
                if check and process.returncode:
                    raise subprocess.CalledProcessError(process.returncode, args, stdout, stderr)
                return stdout.strip()
        except BaseException:
            reap_owned_client(process)
            raise
