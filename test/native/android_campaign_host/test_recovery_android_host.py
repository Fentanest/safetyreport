"""Actual Android channel/SQLite host transport. Not a Dart source/recovery-approval verdict."""
import json
import os
import shutil
import signal
import sys
from pathlib import Path
import subprocess
import tempfile
import uuid

ROOT=Path(__file__).resolve().parents[3]
HOST=ROOT/'.agent-runs/control-recovery-host'
with tempfile.TemporaryDirectory(prefix='recovery-android-host-smoke-',dir=HOST) as directory:
    process=subprocess.Popen([str(HOST/'campaign-recovery-host'),directory],stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
    def send(value):
        assert 'expect' not in value
        process.stdin.write(json.dumps(value)+'\n');process.stdin.flush()
        line=process.stdout.readline();assert line, 'actual Android host exited before reply'
        return json.loads(line)
    def native(method,**payload):
        reply=send(dict(op='native_request',args=dict(businessMethod=method,payload=payload)))
        assert reply.get('disposition')=='AcceptedMine', reply
        return reply['reply']['result']
    try:
        assert send(dict(op='snapshot'))['initialized'] is False
        send(dict(op='new_session',kind='worker',task='community-upload-wake-v3'))
        ready=send(dict(op='worker.ready'))
        assert send(dict(op='snapshot'))['initialized'] is False and ready['controlBinding'] is None
        desc=ready['completionSession'];completion=str(uuid.uuid4())
        finished=send(dict(op='worker.finish',args=dict(outcome='not_eligible',completion=dict(sessionId=desc['sessionId'],engineId=desc['engineId'],runId=desc['runId'],completionId=completion,ownerRevision=0,control='unused'))))
        assert finished['control']=='unused' and send(dict(op='snapshot'))['initialized'] is False
        print('PASS actual native memory-only Worker lifecycle / no control DB')
        send(dict(op='new_session',kind='engine'))
        status=send(dict(method='status',args=dict(protocol=2)))
        assert status['completionSession']==send(dict(op='currentSession'))['currentSession']
        d=str(uuid.uuid4());boot=native('beginBootstrap');native('bootstrapDbVerified',capability=boot['capability'],dbUuid=d)
        parent=native('enterOrCoalesceDriver',dbUuid=d)['handle'];assert native('enterUnit',handle=parent)['grant']
        native('end',handle=parent)
        packet={k:status[k] for k in ['ledgerEpoch','processEpoch','rootId','generation','producerCapability']}
        packet.update(protocol=2,producer='dartRoot',sessionId=status['completionSession']['sessionId'],completionId=str(uuid.uuid4()),ownerRevision=1)
        closed=send(dict(method='finishOwnedScope',args=packet));assert closed['disposition']=='OwnedScopeClosed'
        assert send(dict(method='finishOwnedScope',args=packet))==closed
        before=send(dict(op='counts'));assert before['request_stream']==before['request_producer']==0
        send(dict(op='new_session',kind='engine'))
        denied=send(dict(method='finishOwnedScope',args=packet));assert denied['code']=='CompletionMismatch' and denied['accepted'] is None, denied
        assert send(dict(op='counts'))['request_stream']==0
        print('PASS actual Android MethodChannel, native producer, SQLite GC, completion cache and case29 raw negative')
    finally:
        process.stdin.close();code=process.wait(timeout=30)
        if code:print(process.stderr.read()[-6000:])
        assert code==0


if sys.platform == 'linux':
    # Exercise the generated launcher without a caller-supplied JVM temp path.
    # A missing flag must fail before SIGKILL, allowing the JVM's cleanup hook.
    before = {p.name for p in Path('/tmp').glob('robolectric*')}
    env = os.environ.copy()
    for key in ('JAVA_TOOL_OPTIONS', '_JAVA_OPTIONS', 'JDK_JAVA_OPTIONS'):
        env.pop(key, None)
    with tempfile.TemporaryDirectory(prefix='recovery-android-host-cut-', dir=HOST) as directory:
        log = Path(directory) / 'stderr.txt'
        with log.open('w+') as stderr:
            child = subprocess.Popen(
                [str(HOST / 'campaign-recovery-host'), directory],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=stderr,
                text=True, env=env,
            )
            expected = HOST / 'jvm-tmp' / f'pid-{child.pid}'
            try:
                child.stdin.write('{"op":"snapshot"}\n')
                child.stdin.flush()
                assert json.loads(child.stdout.readline())['initialized'] is False
                args = Path(f'/proc/{child.pid}/cmdline').read_bytes().split(b'\0')
                assert os.fsencode(f'-Djava.io.tmpdir={expected}') in args, (
                    'generated Android host did not isolate the actual JVM temp directory'
                )
                assert expected.is_dir()
                child.kill()
                assert child.wait(timeout=30) == -signal.SIGKILL
                after = {p.name for p in Path('/tmp').glob('robolectric*')}
                assert not after - before, sorted(after - before)
            finally:
                child.stdin.close()
                if child.poll() is None:
                    try:
                        child.wait(timeout=30)
                    except subprocess.TimeoutExpired:
                        child.kill()
                        child.wait(timeout=30)
                child.stdout.close()
                if expected.exists():
                    shutil.rmtree(expected)
    print('PASS actual host JVM temp flag and zero new system Robolectric directories after SIGKILL')
