"""Compile isolated production-source copies; kill native-owned optlink-3 mutations.

No git checkout/edit of the worktree source, no expectations passed to a native adapter.
Existing UUID generation is a Dart-owned mutation and is explicitly NOT_RUN here.
"""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[3]
NATIVE = ROOT / 'packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation'
LOG = Path(os.environ.get('BARRIER_MUTATION_LOG', str(ROOT / '.agent-runs/barrier-mutations')))
LOG.mkdir(parents=True, exist_ok=True)
MUTATIONS = {
    'internal_collect_removed': ('        releaseQuiescentInternalStops()\n', ''),
    'normal_confirmation_removed': ('b.text("state")=="Released" && b.optBoolean("actualReleaseConfirmed",false) && b.text("id") !in refs', 'b.text("state")=="Released" && b.text("id") !in refs'),
    'fenced_early_return_restored': ('if(p.text("state")=="Ended")return result("Ended")\n                // Validate', 'if(p.text("state") in setOf("Ended","Fenced","Revoking"))return result(p.text("state"))\n                // Validate'),
    'internal_release_forces_ready': ('        // Deliberately no writes to resetState, boundDbUuid or resetTargetUuid.', '        val c=control();c.put("resetState","Ready");save(c)'),
    'owner_id_classifies_internal': ('it.optString("origin","unknown")=="native_db_reset" && !it.optBoolean', 'it.optString("ownerId")=="db_reset_observed" && !it.optBoolean'),
    'normal_allowed_before_verification': ('if(!allowReset && c.text("resetState")!="Ready") throw ControlError("StorageWait")', 'if(false && !allowReset && c.text("resetState")!="Ready") throw ControlError("StorageWait")'),
}
results = []
for name, replacement in [('baseline', None), *MUTATIONS.items()]:
    with tempfile.TemporaryDirectory(prefix='barrier-mutant-') as temp:
        native = Path(temp) / 'native';shutil.copytree(NATIVE, native)
        if replacement:
            file = native / 'CampaignLedger.kt';source = file.read_text();before, after = replacement
            assert source.count(before) == 1, (name, 'mutation anchor changed')
            file.write_text(source.replace(before, after))
        out = Path(temp) / 'host'
        env = dict(os.environ, CAMPAIGN_NATIVE_SOURCE=str(native), CAMPAIGN_HOST_OUT=str(out))
        with (LOG / (name + '-build.log')).open('w') as log:
            compiled = subprocess.run(['python3', str(Path(__file__).with_name('build_v2.py'))], cwd=ROOT, env=env, stdout=log, stderr=subprocess.STDOUT)
        assert compiled.returncode == 0, (name, 'compile failure is not a killed mutation')
        java = str(Path(os.environ['JAVA_HOME']) / 'bin/java')
        cp = os.pathsep.join(str(p) for p in [out / 'control-v2-host.jar', *sorted(p for p in out.glob('*.jar') if p.name != 'control-v2-host.jar')])
        with (LOG / (name + '-run.log')).open('w') as log:
            run = subprocess.run([java, '-XX:ActiveProcessorCount=2', '-Xmx256m', '-cp', cp, 'com.fentanest.community_attestation.BarrierMutationMain', str(ROOT / 'contracts/campaign-control-v2/golden-transitions.json')], cwd=ROOT, stdout=log, stderr=subprocess.STDOUT)
        killed = run.returncode != 0
        results.append(dict(mutation=name, outcome='KILLED' if killed else 'PASS', native_runtime=True))
        print(json.dumps(results[-1]), flush=True)
        assert killed == (name != 'baseline'), (name, 'baseline failed or mutant survived')
results.append(dict(mutation='existing_uuid_auto_generation', outcome='NOT_RUN', owner='Dart'))
(LOG / 'summary.json').write_text(json.dumps(results, indent=2) + '\n')
