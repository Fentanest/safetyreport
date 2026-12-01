"""Real SQLite/session assertions against isolated native overlays, never worktree reversions."""
import json
import os
from pathlib import Path
import subprocess
import tempfile

from child_jvm_tmp import OWNER, child_jvm_tmp, java_tmpdir_arg

ROOT = Path(__file__).resolve().parents[3]
LOG = Path(os.environ.get('UNASSIGNED_MUTATION_LOG', str(ROOT / '.agent-runs/unassigned-cancel-mutations')))
LOG.mkdir(parents=True, exist_ok=True)
cp = (ROOT / '.agent-runs/control-recovery-host/runtime-classpath.txt').read_text()
main = str(ROOT / 'build/community_attestation/tmp/kotlin-classes/debug')
compile_cp = main + os.pathsep + cp
friends = ','.join(p for p in compile_cp.split(os.pathsep) if '/build/community_attestation/' in p or '/build/app_file_storage/' in p)
java = str(Path(os.environ['JAVA_HOME']) / 'bin/java')
cache = Path.home() / '.gradle/caches/modules-2/files-2.1'
compiler = next((cache / 'org.jetbrains.kotlin/kotlin-compiler-embeddable/2.4.0').rglob('*.jar'))
tools = [str(p) for p in (ROOT / '.agent-runs/control-v2-host').glob('*.jar') if p.name not in {'compiler.jar', 'control-v2-host.jar'}]
compiler_cp = os.pathsep.join([str(compiler), cp, *tools])
prefix = ROOT / 'packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation'
variants = {
    'signature': [('CampaignControlV2.kt', 'if(!MessageDigest.isEqual(sign(core(t)).toByteArray(Charsets.US_ASCII),t.getString("intentTicket").toByteArray(Charsets.US_ASCII)))', 'if(false)')],
    'producer_capability': [('CampaignControlV2.kt', 't.text("producer")!=caller || a.capabilities[caller]!=t.getString("producerCapability")', 't.text("producer")!=caller')],
    'root_binding': [('CampaignControlV2.kt', 'if(v.text("rootId")!=a.rootId)', 'if(false)')],
    'epoch_fence': [('CampaignControlV2.kt', 'if(v.text("ledgerEpoch")!=control().text("ledgerEpoch") || v.text("processEpoch")!=ledger.processEpoch)', 'if(false)')],
    'pending_root_pin': [('CampaignControlV2.kt', 'state.has("current") || (state.has("unassignedCancel") && !state.getJSONObject("unassignedCancel").flag("acked"))', 'state.has("current")')],
    'early_ack': [('CampaignControlV2.kt', 'if(phase=="ack")throw ControlError("InvalidTransition")', 'if(false)throw ControlError("InvalidTransition")')],
    'closing_fresh_stage': [
        ('NativeCompletionSession.kt', '"stageRequest"->args.optJSONObject("ticket")?.optString("lane")=="settle"', '"stageRequest"->true'),
        ('CampaignControlV2.kt', 'if(a.admissionClosed && lane=="work")throw ControlError("InvalidTransition")', 'if(false)throw ControlError("InvalidTransition")'),
    ],
    'lost_issue_replay': [('NativeCompletionSession.kt', ' || boundLedger!!.v2.isCurrentIssueReplay(root!!,args)', '')],
}
summary = []
OWNER.mkdir(parents=True, exist_ok=True)
for variant in ['baseline', *variants]:
    with tempfile.TemporaryDirectory(prefix='unassigned-native-overlay-', dir=OWNER) as tmp:
        directory = Path(tmp)
        sources = []
        for name in ['CampaignControlV2.kt', 'NativeCompletionSession.kt']:
            source = (prefix / name).read_text()
            for file, before, after in variants.get(variant, []):
                if file == name:
                    count = source.count(before)
                    assert count == (2 if variant == 'closing_fresh_stage' and name == 'CampaignControlV2.kt' else 1), (variant, name, count)
                    source = source.replace(before, after)
            file = directory / name
            file.write_text(source)
            sources.append(str(file))
        jar = directory / 'native-overlay.jar'
        cmd = [java, '-XX:ActiveProcessorCount=2', '-Xmx768m', '-cp', compiler_cp, 'org.jetbrains.kotlin.cli.jvm.K2JVMCompiler', '-no-stdlib', '-no-reflect', '-jvm-target', '17', '-module-name', 'com.fentanest.community_attestation_community_attestation_debug', '-classpath', compile_cp, '-Xfriend-paths=' + friends, '-d', str(jar), *sources]
        with (LOG / (variant + '-compile.log')).open('w') as log:
            result = subprocess.run(cmd, cwd=ROOT, stdout=log, stderr=subprocess.STDOUT)
        assert result.returncode == 0, (variant, 'compilation failure is not a killed mutation')
        with child_jvm_tmp() as jtmp:
            cmd = [java, java_tmpdir_arg(jtmp), '--add-opens=java.base/java.io=ALL-UNNAMED', '-XX:ActiveProcessorCount=2', '-Xmx768m', '-cp', str(jar) + os.pathsep + cp, 'org.junit.runner.JUnitCore', 'com.fentanest.community_attestation.CampaignUnassignedCancelTest']
            with (LOG / (variant + '-run.log')).open('w') as log:
                result = subprocess.run(cmd, cwd=ROOT / 'packages/community_attestation/android', stdout=log, stderr=subprocess.STDOUT)
        failed = result.returncode != 0
        item = dict(variant=variant, result='KILLED' if failed else 'PASS', actual_native_sqlite_session=True)
        summary.append(item)
        print(json.dumps(item), flush=True)
        assert failed == (variant != 'baseline'), (variant, 'baseline failed or mutation survived')
(LOG / 'summary.json').write_text(json.dumps(summary, indent=2) + '\n')
