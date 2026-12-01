"""ENGINE-ORPHAN native mutations (optlink-4.8 section 9): each mutated production source is compiled into an
isolated overlay jar placed BEFORE the real Robolectric host classes; the worktree is never modified. The real
host vertical tests (real control channel + real app_file_storage plugin) must PASS on baseline and FAIL on every
mutation. Dart-side mutations (pending-false return, stop handler, early pop) are in the Dart worktree runner.
"""
import json
import os
from pathlib import Path
import shlex
import subprocess
import tempfile

from child_jvm_tmp import OWNER, child_jvm_tmp, java_tmpdir_arg

ROOT = Path(__file__).resolve().parents[3]
HOST = ROOT / '.agent-runs/control-recovery-host'
LOG = Path(os.environ.get('ENGINE_ORPHAN_MUTATION_LOG', str(ROOT / '.agent-runs/engine-orphan-mutations')))
LOG.mkdir(parents=True, exist_ok=True)
cp = (HOST / 'runtime-classpath.txt').read_text()
host_jar = HOST / 'control-v2-host.jar'
java = str(Path(os.environ['JAVA_HOME']) / 'bin/java')
cache = Path.home() / '.gradle/caches/modules-2/files-2.1'
compiler = next((cache / 'org.jetbrains.kotlin/kotlin-compiler-embeddable/2.4.0').rglob('*.jar'))
tools = [str(p) for p in (ROOT / '.agent-runs/control-v2-host').glob('*.jar') if p.name not in {'compiler.jar', 'control-v2-host.jar'}]
compiler_cp = os.pathsep.join([str(compiler), cp, *tools])
CA = 'packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation/'
FS = 'packages/app_file_storage/android/src/main/kotlin/com/fentanest/app_file_storage/'
MODULES = {CA: ('com.fentanest.community_attestation_community_attestation_debug', 'build/community_attestation/tmp/kotlin-classes/debug'),
           FS: ('com.fentanest.app_file_storage_app_file_storage_debug', 'build/app_file_storage/tmp/kotlin-classes/debug')}
TESTS = ['test_engine_orphan_host.py', 'test_engine_orphan_activeio_host.py', 'test_engine_orphan_recovery_source_host.py', 'test_engine_orphan_waiter_host.py', 'test_engine_orphan_rootgc_host.py']
variants = {
    'detach_deletes_capability': [(CA + 'NativeCompletionSession.kt', 'boundLedger?.bootstrapGate?.seal(engineId) {task ->submit(task)}', 'boundLedger?.bootstrapActualEnd(engineId)')],
    # The controlBootstrap admission (bootstrapRecord). The same-shaped admit in sourceRecord is a separate variant
    # below, so each target is the admit line plus its own Held line and still occurs exactly once.
    'skip_storage_registration': [(FS + 'DatabaseBridge.kt',
        '        gate.admit(capability,owner,id,binding)\n        try { held[id]=Held(p,Borrowed(),owner,System.currentTimeMillis(),tag=tag,bootstrap=capability) }',
        '        try { held[id]=Held(p,Borrowed(),owner,System.currentTimeMillis(),tag=tag,bootstrap=capability) }')],
    # O1 controlRecoverySource admission (sourceRecord): source I/O is registered under its sourceCheckId owner.
    'skip_recovery_source_registration': [(FS + 'DatabaseBridge.kt',
        '        gate.admit(capability,owner,id,binding)\n        try { held[id]=Held(p,Borrowed(),owner,System.currentTimeMillis(),tag=tag,bootstrap=capability,recoverySource=true) }',
        '        try { held[id]=Held(p,Borrowed(),owner,System.currentTimeMillis(),tag=tag,bootstrap=capability,recoverySource=true) }')],
    'drained_before_actual_close': [(FS + 'DatabaseBridge.kt', '(if(h.bootstrap!=null) (p[0]=="scope" && p[2].toIntOrNull() in closedScopes) else', '(if(h.bootstrap!=null) (p[0]=="scope" && (p[2].toIntOrNull() in closedScopes || p[2].toIntOrNull() in closedReservations)) else')],
    'remove_original_capability_cas': [(CA + 'CampaignLedger.kt', 'if(c.text("health")=="Recovering" && b!=null && b.optString("id")==capability && b.optString("engineId")==engine &&\n            bootstrapGate.drainedOrphan(capability,engine))', 'if(c.text("health")=="Recovering" && b!=null)')],
    # Ignore every reference the root still holds (engine resource rows, staged head, non-terminal receipt);
    # one guard alone is redundant with the others, so the mutation removes the whole reference family.
    'ignore_root_refs': [
        (CA + 'CampaignControlV2.kt', '            if(listOf("participant","permit","barrier").any {table ->ledger.v2Count(table)>0 && ledger.v2AnyForEngine(table,engineId)})return@v2Transaction false\n', ''),
        (CA + 'CampaignControlV2.kt', '                if(read("request_head",id)!=null)return@v2Transaction false // staged, not executed: not terminal\n', ''),
        (CA + 'CampaignControlV2.kt', '                if(!terminal)return@v2Transaction false\n', ''),
        (CA + 'CampaignControlV2.kt', '                    if(!unassignedBootstrap && !stagedBootstrap)return@v2Transaction false\n', ''),
    ],
    'epoch_rewrite': [(CA + 'CampaignLedger.kt', 'if(!bootstrapGate.drainedOrphan(held.text("id"),held.text("engineId")))return result("Busy")', 'c.put("ledgerEpoch",uuid())')],
}
summary = []
OWNER.mkdir(parents=True, exist_ok=True)
for variant in ['baseline', *variants]:
    with tempfile.TemporaryDirectory(prefix='engine-orphan-overlay-', dir=OWNER) as tmp:
        directory = Path(tmp)
        jars = []
        for prefix, (module, classes) in MODULES.items():
            changes = [c for c in variants.get(variant, []) if c[0].startswith(prefix)]
            if not changes:
                continue
            sources = []
            for name in sorted({c[0] for c in changes}):
                text = (ROOT / name).read_text()
                for file, before, after in changes:
                    if file == name:
                        assert text.count(before) == 1, (variant, name, text.count(before))
                        text = text.replace(before, after)
                out = directory / Path(name).name
                out.write_text(text)
                sources.append(str(out))
            jar = directory / (module + '.jar')
            compile_cp = str(ROOT / classes) + os.pathsep + str(host_jar) + os.pathsep + cp
            friends = ','.join(str(ROOT / c) for _, c in MODULES.values())
            cmd = [java, '-XX:ActiveProcessorCount=2', '-Xmx768m', '-cp', compiler_cp, 'org.jetbrains.kotlin.cli.jvm.K2JVMCompiler', '-no-stdlib', '-no-reflect',
                   '-jvm-target', '17', '-module-name', module, '-classpath', compile_cp, '-Xfriend-paths=' + friends, '-d', str(jar), *sources]
            with (LOG / f'{variant}-compile.log').open('a') as log:
                result = subprocess.run(cmd, cwd=ROOT, stdout=log, stderr=subprocess.STDOUT)
            assert result.returncode == 0, (variant, 'compilation failure is not a killed mutation')
            jars.append(str(jar))
        launcher = directory / 'host'
        failures = []
        for test in TESTS:
            with child_jvm_tmp() as jtmp:
                command = [
                    java, java_tmpdir_arg(jtmp), '--add-opens=java.base/java.io=ALL-UNNAMED',
                    '-XX:ActiveProcessorCount=2', '-Xmx768m',
                    '-cp', os.pathsep.join([*jars, str(host_jar), cp]),
                    'com.fentanest.community_attestation.ControlRecoveryNativeHostMain',
                ]
                launcher.write_text(f"""#!/usr/bin/env python3
import os, sys

target = os.path.abspath(sys.argv[1])
os.chdir({str(ROOT / 'packages/community_attestation/android')!r})
command = {command!r} + [target, {str(HOST)!r}]
os.execv(command[0], command)
""")
                launcher.chmod(0o755)
                with (LOG / f'{variant}-{test}.log').open('w') as log:
                    result = subprocess.run(
                        ['python3', str(ROOT / 'test/native/android_campaign_host' / test)],
                        env=dict(os.environ, ENGINE_ORPHAN_LAUNCHER=str(launcher), ENGINE_ORPHAN_ROOTS='50'),
                        stdout=log, stderr=subprocess.STDOUT, timeout=600,
                    )
            if result.returncode != 0:
                failures.append(test)
        killed = bool(failures)
        item = dict(variant=variant, result='KILLED' if killed else 'PASS', failedTests=failures)
        summary.append(item)
        print(json.dumps(item), flush=True)
        assert killed == (variant != 'baseline'), (variant, 'baseline failed or mutation survived')
(LOG / 'summary.json').write_text(json.dumps(summary, indent=2) + '\n')
print('PASS engine-orphan native mutations: baseline PASS, every mutation KILLED', flush=True)
