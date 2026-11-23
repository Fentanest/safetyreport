"""Durable host-side consumption; independent of per-checkpoint result folders."""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re


class ConsumedRun:
    def __init__(self, serial, package, run):
        if not isinstance(run, str) or not re.fullmatch(r'[0-9a-f]{32}', run):
            raise ValueError('invalid kill run nonce')
        root = Path(os.environ.get('XDG_STATE_HOME', str(Path.home() / '.local/state')))
        self.root = root / 'safetyreport/restore-gate/consumed-runs'
        self.identity = {'serial': serial, 'package': package, 'run': run}
        name = hashlib.sha256(json.dumps(self.identity, sort_keys=True).encode()).hexdigest()
        self.record = self.root / f'{name}.json'
        self.lock = self.root / f'{name}.lock'
        self.handle = None

    def __enter__(self):
        self.root.mkdir(parents=True, exist_ok=True, mode=0o700)
        self.handle = self.lock.open('a')
        try:
            fcntl.flock(self.handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            if self.record.exists():
                raise ValueError('kill run already consumed: restored receipt copies cannot be verified')
        except BaseException:
            self.handle.close()
            raise
        return self

    def consume(self):
        # Exclusive creation + fsync precede deleting the movable receipt.
        with self.record.open('x') as output:
            json.dump(self.identity, output)
            output.flush()
            os.fsync(output.fileno())
        descriptor = os.open(self.root, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(descriptor)
        finally:
            os.close(descriptor)

    def __exit__(self, *args):
        self.handle.close()
