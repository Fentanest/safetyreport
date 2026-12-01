"""child_jvm_tmp: a child's own java.io.tmpdir is removed after the child is killed, and nothing else is touched."""
from pathlib import Path
import os
import signal
import subprocess
import sys
import tempfile

from child_jvm_tmp import OWNER, ROOT, child_jvm_tmp

HERE = Path(__file__).resolve().parent


def entries(folder):
    return sorted(str(p.relative_to(folder)) for p in Path(folder).rglob('*'))


# CI can reclaim the child directory after a killed parent. Local runs keep the git-ignored checkout location.
scratch = os.environ.get('SR_CI_SCRATCH')
if scratch:
    assert OWNER == Path(scratch) / 'child-jvm-tmp'
else:
    assert OWNER == ROOT / '.agent-runs/child-jvm-tmp'
    subprocess.run(['git', 'check-ignore', '-q', str(OWNER / 'jvm-tmp-x')], cwd=ROOT, check=True)

OWNER.mkdir(parents=True, exist_ok=True)
with tempfile.TemporaryDirectory(prefix='child-jvm-tmp-test-', dir=OWNER) as raw:
    owner = Path(raw) / 'owner'
    # Someone else's entries in the owner folder, including one with the same prefix: never touched.
    (owner / 'jvm-tmp-not-mine').mkdir(parents=True)
    (owner / 'jvm-tmp-not-mine/marker').write_text('keep')
    (owner / 'other-file').write_text('keep')
    others = entries(owner)

    # 1. A child killed with SIGKILL (like Runtime.halt, it runs no cleanup of its own): its folder is still removed.
    with child_jvm_tmp(owner) as folder:
        assert folder.parent == owner and folder.name.startswith('jvm-tmp-')
        child = subprocess.Popen(['sh', '-c', 'mkdir "$0/robolectric-nativeruntime1" && head -c 1048576 /dev/zero > "$0/robolectric-nativeruntime1/lib.so" && kill -9 $$', str(folder)])
        assert child.wait() == -signal.SIGKILL
        assert (folder / 'robolectric-nativeruntime1/lib.so').stat().st_size == 1048576
    assert not folder.exists() and entries(owner) == others, entries(owner)

    # 2. The block fails: the folder is still removed and the failure is not hidden.
    try:
        with child_jvm_tmp(owner) as folder:
            (folder / 'robolectric-no-test-yet1').mkdir()
            raise RuntimeError('child failed')
    except RuntimeError as error:
        assert str(error) == 'child failed'
    else:
        raise AssertionError('failure swallowed')
    assert not folder.exists() and entries(owner) == others, entries(owner)

    # 3. Symbolic links inside the folder are removed as links: what they point to, outside, is untouched.
    outside = Path(raw) / 'outside'
    (outside / 'dir').mkdir(parents=True)
    (outside / 'dir/marker').write_text('keep')
    (outside / 'file-marker').write_text('keep')
    with child_jvm_tmp(owner) as folder:
        (folder / 'nested').mkdir()
        (folder / 'nested/link-to-dir').symlink_to(outside / 'dir', target_is_directory=True)
        (folder / 'link-to-file').symlink_to(outside / 'file-marker')
    assert not folder.exists() and entries(owner) == others, entries(owner)
    assert (outside / 'dir/marker').read_text() == 'keep' and (outside / 'file-marker').read_text() == 'keep'

    # 4. The parent itself is killed while its child's folder is in use: the folder stays in the owner folder only,
    #    and a later use neither removes it nor anything else that it did not create.
    holder_code = (
        'import sys,time;sys.path.insert(0,sys.argv[1]);from child_jvm_tmp import child_jvm_tmp\n'
        'with child_jvm_tmp(sys.argv[2]) as f:\n'
        ' (f/"robolectric-nativeruntime2").mkdir();print(f,flush=True);time.sleep(600)\n'
    )
    holder = subprocess.Popen([sys.executable, '-c', holder_code, str(HERE), str(owner)], stdout=subprocess.PIPE, text=True)
    held = Path(holder.stdout.readline().strip())
    holder.kill(); holder.wait()
    assert held.parent == owner and (held / 'robolectric-nativeruntime2').is_dir()
    with child_jvm_tmp(owner) as folder:
        assert folder != held
    assert held.is_dir() and entries(owner) == sorted(others + [held.name, held.name + '/robolectric-nativeruntime2'])

print('child_jvm_tmp: killed child, failed block, symlinks, killed parent, and owner scope: PASS')
