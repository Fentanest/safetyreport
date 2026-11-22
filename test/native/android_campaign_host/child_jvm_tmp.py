"""A child JVM's own java.io.tmpdir, inside a folder of this checkout, removed by the parent after the child ends.

Robolectric (NATIVE SQLite) unpacks its native runtime (about 200 MB, `robolectric-nativeruntime*`) and a few other
folders under java.io.tmpdir and removes them only from a JVM shutdown hook (org.robolectric.util.TempDirectory).
Runtime.halt and SIGKILL skip shutdown hooks, so every child that the tests halt or kill used to leave them in the
system temp folder for good (CI runner 235 filled its disk with them).

Each child therefore gets a new folder under `<checkout>/.agent-runs/child-jvm-tmp/`, and the parent removes it when
the child has ended - normally, by failure, or by being killed. Nothing here looks at or removes anything else. If the
parent itself is killed, its folder stays inside the checkout: `.agent-runs/` is git-ignored, and the CI checkout
(actions/checkout, clean: true) runs `git clean -ffdx` before the next job. The Kotlin twin is ChildJvmTmp.kt.
"""
import contextlib
from pathlib import Path
import shutil
import tempfile

ROOT = Path(__file__).resolve().parents[3]
OWNER = ROOT / '.agent-runs/child-jvm-tmp'


@contextlib.contextmanager
def child_jvm_tmp(owner=OWNER):
    """Yield a new folder for one child JVM's java.io.tmpdir; remove it when the block ends (also on errors)."""
    owner = Path(owner)
    owner.mkdir(parents=True, exist_ok=True)
    folder = Path(tempfile.mkdtemp(prefix='jvm-tmp-', dir=owner))
    try:
        yield folder
    finally:
        shutil.rmtree(folder)


def java_tmpdir_arg(folder):
    return f'-Djava.io.tmpdir={folder}'
