package com.fentanest.community_attestation

import org.json.JSONObject
import java.io.File
import java.security.MessageDigest
import java.util.zip.ZipFile

/** Test artifact trust: no process is started until both the bytes and all inputs match. */
internal object CampaignHostArtifact {
    fun requireCurrent(root:File,out:File=File(root,".agent-runs/control-v2-host")):File {
        val rebuild="JAVA_HOME=/opt/android-studio/jbr python3 test/native/android_campaign_host/build_v2.py"
        fun requireArtifact(ok:Boolean,why:String){check(ok){"$why; rebuild current native host: $rebuild"}}
        fun sha(file:File)=MessageDigest.getInstance("SHA-256").digest(file.readBytes()).joinToString(""){"%02x".format(it)}
        val jar=File(out,"control-v2-host.jar");val manifest=File(out,"build-manifest.json")
        requireArtifact(jar.isFile && manifest.isFile,"missing native host artifact/source manifest")
        val facts=JSONObject(manifest.readText());requireArtifact(facts.getInt("version")==1,"unknown native host manifest")
        requireArtifact(sha(jar)==facts.getString("jarSha256"),"native host jar bytes differ from build manifest")
        val embedded=ZipFile(jar).use {zip ->
            val entry=zip.getEntry("META-INF/campaign-host-sources.json")
            requireArtifact(entry!=null,"legacy native host jar has no embedded source manifest")
            JSONObject(zip.getInputStream(entry).bufferedReader().readText())
        }
        val sources=facts.getJSONObject("sources")
        requireArtifact(canonical(sources)==canonical(embedded.getJSONObject("sources")),"native host embedded/external input mismatch")
        val inputs=JSONObject(File(root,"test/native/android_campaign_host/host-inputs.json").readText())
        val expected=listOf("kotlin","metadata").flatMap {key ->inputs.getJSONArray(key).let {list ->(0 until list.length()).map {list.getString(it)}}}.toMutableSet()
        inputs.optJSONArray("additionalInputRoots")?.let {roots ->for(i in 0 until roots.length())File(root,roots.getString(i)).walkTopDown().filter {it.isFile && it.extension in setOf("kt","java","c","h","xml","pem")}.forEach {expected.add(it.relativeTo(root).invariantSeparatorsPath)}}
        requireArtifact(sources.keys().asSequence().toSet()==expected,"native host compiler input set changed")
        for(name in expected) {
            val source=File(root,name)
            requireArtifact(source.isFile && sha(source)==sources.getString(name),"stale native host source: $name")
        }
        return jar
    }
}
