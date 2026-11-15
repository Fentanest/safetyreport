# ENGINE-ORPHAN §5 review P2-2: remove ONE source-lost defense at a time; SourceLostDefenseTest must fail for each.
# Run from the repo root (needs android/gradlew). The source file is always restored.
import subprocess, shutil, re, json
src='packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation/CampaignControlV2.kt'
orig=open(src).read()
muts={
 'callbacksInFlight':("if(a.closed || !a.completionSession.detached || a.callbacksInFlight!=0)return@v2Transaction false","if(a.closed || !a.completionSession.detached)return@v2Transaction false"),
 'bootstrapRowEngine':('if(c.optJSONObject("bootstrap")?.optString("engineId")==engineId)return@v2Transaction false',''),
 'liveResources':('if(listOf("participant","permit","barrier").any {table ->ledger.v2Count(table)>0 && ledger.v2AnyForEngine(table,engineId)})return@v2Transaction false',''),
 'requestHead':('if(read("request_head",id)!=null)return@v2Transaction false',''),
 'nonTerminalReceipt':('if(!terminal)return@v2Transaction false',''),
 'cancelPurpose':('if(!cache.flag("acked") && cache.getJSONObject("ticket").optString("purpose")!="bootstrap")return@v2Transaction false','Unit'),
}
env=dict(__import__('os').environ, JAVA_HOME='/opt/android-studio/jbr', GRADLE_OPTS='-Dorg.gradle.daemon=false')
res={}
try:
    for name,(old,new) in muts.items():
        assert orig.count(old)==1,name
        open(src,'w').write(orig.replace(old,new))
        subprocess.run(['./gradlew',':community_attestation:testDebugUnitTest','--tests','com.fentanest.community_attestation.SourceLostDefenseTest','-q'],cwd='android',env=env,capture_output=True)
        x=open('build/community_attestation/test-results/testDebugUnitTest/TEST-com.fentanest.community_attestation.SourceLostDefenseTest.xml').read()
        failed=sorted(set(re.findall(r'<testcase name="([^"]+)"[^>]*>\s*<failure',x)))
        res[name]=failed; print(name, 'KILLED' if failed else 'SURVIVED', failed, flush=True)
finally:
    open(src,'w').write(orig)
print(json.dumps(res))
