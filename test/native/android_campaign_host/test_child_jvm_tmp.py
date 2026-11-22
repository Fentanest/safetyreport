"""child_jvm_tmp: a child's own java.io.tmpdir is gone after the child is killed, and after its parent is killed too."""
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time

from child_jvm_tmp import PREFIX, child_jvm_tmp, sweep_abandoned

HERE = Path(__file__).resolve().parent
java = str(Path(os.environ['JAVA_HOME']) / 'bin/java')


def entries(base):
    return sorted(p.name for p in Path(base).iterdir())


def wait_line(process):
    line = process.stdout.readline().strip()
    assert line, process.wait()
    return line


with tempfile.TemporaryDirectory(prefix='child-jvm-tmp-test-') as raw:
    base = Path(raw)

    # 1. A child killed with SIGKILL (like Runtime.halt, it runs no cleanup of its own): its folder is still removed.
    with child_jvm_tmp(base) as folder:
        child = subprocess.Popen(['sh', '-c', 'mkdir "$0/robolectric-nativeruntime1" && head -c 1048576 /dev/zero > "$0/robolectric-nativeruntime1/lib.so" && kill -9 $$', str(folder)])
        assert child.wait() == -signal.SIGKILL
        assert (folder / 'robolectric-nativeruntime1/lib.so').stat().st_size == 1048576
    assert entries(base) == [], entries(base)

    # 2. The block fails: the folder is still removed and the failure is not hidden.
    try:
        with child_jvm_tmp(base) as folder:
            (folder / 'robolectric-no-test-yet1').mkdir()
            raise RuntimeError('child failed')
    except RuntimeError as error:
        assert str(error) == 'child failed'
    else:
        raise AssertionError('failure swallowed')
    assert entries(base) == [], entries(base)

    # 3. The parent itself is killed while its child's folder is in use. Its folder stays only until the next user.
    holder_code = (
        'import sys,time;sys.path.insert(0,sys.argv[1]);from child_jvm_tmp import child_jvm_tmp\n'
        'with child_jvm_tmp(sys.argv[2]) as f:\n'
        ' (f/"robolectric-nativeruntime2").mkdir();print(f,flush=True);time.sleep(600)\n'
    )
    holder = subprocess.Popen([sys.executable, '-c', holder_code, str(HERE), str(base)], stdout=subprocess.PIPE, text=True)
    held = Path(wait_line(holder))
    assert sweep_abandoned(base) == [] and held.is_dir(), 'a live owner\'s folder was removed'
    holder.kill(); holder.wait()
    assert held.is_dir() and held.with_suffix('.lock').is_file()
    assert sweep_abandoned(base) == [held.name]
    assert entries(base) == [], entries(base)

    # 4. Same lock protocol as the Kotlin twin (ChildJvmTmp.kt uses FileChannel.lock): a Java holder's folder is kept
    #    while it lives and removed after it is killed.
    java_src = base.parent / (base.name + '-Hold.java')
    java_src.write_text(
        'import java.nio.channels.FileChannel;import java.nio.file.*;import static java.nio.file.StandardOpenOption.*;\n'
        'public class Hold{public static void main(String[] a)throws Exception{Path d=Paths.get(a[0]);'
        'Path l=d.resolve("' + PREFIX + 'java1.lock");FileChannel c=FileChannel.open(l,CREATE_NEW,READ,WRITE);c.lock();'
        'Files.createDirectories(d.resolve("' + PREFIX + 'java1/robolectric-nativeruntime3"));'
        'System.out.println("locked");System.out.flush();Thread.sleep(600000);}}\n')
    try:
        jholder = subprocess.Popen([java, str(java_src), str(base)], stdout=subprocess.PIPE, text=True)
        assert wait_line(jholder) == 'locked'
        assert sweep_abandoned(base) == [] and (base / (PREFIX + 'java1')).is_dir(), 'a live Java owner\'s folder was removed'
        jholder.kill(); jholder.wait()
        assert sweep_abandoned(base) == [PREFIX + 'java1']
        assert entries(base) == [], entries(base)
    finally:
        java_src.unlink()

    # 5. A new folder sweeps abandoned ones first.
    stale = subprocess.Popen([sys.executable, '-c', holder_code, str(HERE), str(base)], stdout=subprocess.PIPE, text=True)
    stale_folder = Path(wait_line(stale)); stale.kill(); stale.wait()
    with child_jvm_tmp(base) as folder:
        assert not stale_folder.exists() and entries(base) == sorted([folder.name, folder.name + '.lock'])
    assert entries(base) == [], entries(base)

print('child_jvm_tmp: killed child, failed block, killed parent (Python and Java owners), sweep on next use: PASS')
