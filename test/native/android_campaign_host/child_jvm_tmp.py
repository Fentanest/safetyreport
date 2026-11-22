"""A child JVM's own java.io.tmpdir, removed by the parent after the child ends.

Robolectric (NATIVE SQLite) unpacks its native runtime (about 200 MB, `robolectric-nativeruntime*`) and a few other
folders under java.io.tmpdir and removes them only from a JVM shutdown hook (org.robolectric.util.TempDirectory).
Runtime.halt and SIGKILL skip shutdown hooks, so every child that the tests halt or kill used to leave them in the
system temp folder for good (CI runner 235 filled its disk with them).

Each child therefore gets a folder of its own, and the parent removes it when the child has ended - normally, by
failure, or by being killed. If the parent itself is killed, the folder stays behind with an unlocked lock file next
to it; the next user of this module (or of the Kotlin twin ChildJvmTmp.kt, same names and lock protocol) removes it.

Lock protocol (shared with ChildJvmTmp.kt): `<tmp>/safetyreport-child-jvm-<id>.lock` holds a POSIX record lock for as
long as its folder `<tmp>/safetyreport-child-jvm-<id>/` is in use. A lock that anyone can take belongs to an owner
that is gone. The owner creates and locks the lock file before it creates the folder; the remover deletes the folder
before the lock file, both while holding the lock.
"""
import contextlib
import fcntl
import os
from pathlib import Path
import shutil
import tempfile

PREFIX = 'safetyreport-child-jvm-'
_held = set()  # POSIX record locks do not exclude the process that holds them, so this process tracks its own


def _remove(lock_path, folder):
    if folder.exists():
        shutil.rmtree(folder)
    lock_path.unlink()


def sweep_abandoned(base):
    """Remove folders whose owner died before it could remove them. Returns the removed folder names."""
    removed = []
    for lock_path in sorted(Path(base).glob(PREFIX + '*.lock')):
        if lock_path in _held:
            continue
        try:
            fd = os.open(lock_path, os.O_RDWR)
        except FileNotFoundError:
            continue  # its owner or another sweeper removed it meanwhile
        try:
            try:
                fcntl.lockf(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except (BlockingIOError, PermissionError):
                continue  # owner alive
            try:
                same = os.fstat(fd).st_ino == os.stat(lock_path).st_ino
            except FileNotFoundError:
                same = False
            if same:
                folder = lock_path.with_suffix('')
                _remove(lock_path, folder)
                removed.append(folder.name)
        finally:
            os.close(fd)
    return removed


@contextlib.contextmanager
def child_jvm_tmp(base=None):
    """Yield a new folder for one child JVM's java.io.tmpdir; remove it when the block ends (also on errors)."""
    base = Path(base or tempfile.gettempdir())
    sweep_abandoned(base)
    while True:
        fd, raw = tempfile.mkstemp(prefix=PREFIX, suffix='.lock', dir=base)
        lock_path = Path(raw)
        fcntl.lockf(fd, fcntl.LOCK_EX)
        try:
            if os.fstat(fd).st_ino == os.stat(lock_path).st_ino:
                break  # still linked: no sweeper took this lock file in the moment before we locked it
        except FileNotFoundError:
            pass
        os.close(fd)
    folder = lock_path.with_suffix('')
    _held.add(lock_path)
    try:
        folder.mkdir(mode=0o700)
        yield folder
    finally:
        try:
            _remove(lock_path, folder)
        finally:
            _held.discard(lock_path)
            os.close(fd)


def java_tmpdir_arg(folder):
    return f'-Djava.io.tmpdir={folder}'
