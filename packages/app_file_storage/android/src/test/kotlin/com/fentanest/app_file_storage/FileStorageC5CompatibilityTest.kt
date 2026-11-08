package com.fentanest.app_file_storage

import android.app.Application
import android.util.AtomicFile
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.File

/** Old Android AtomicFile/raw-line readers, not a new encoder used twice. */
@RunWith(RobolectricTestRunner::class)
@Config(manifest=Config.NONE, application=Application::class, sdk=[24,28,29,33,35])
class FileStorageC5CompatibilityTest {
    @Test fun oldWriterNewReaderAndNewWriterOldReaderPreserveEveryByte() {
        val root=File(RuntimeEnvironment.getApplication().cacheDir,"c5-${java.util.UUID.randomUUID()}").apply{mkdirs()}
        val vectors=linkedMapOf(
            "sequence" to "42",
            "installation" to "11111111-1111-4111-8111-111111111111",
            "state" to "{\"format_version\":1,\"install_id\":\"11111111-1111-4111-8111-111111111111\",\"pending_append\":null,\"streams\":{}}",
            "probe" to "{\"한글\":\"두 줄\\n자료\",\"empty\":\"\",\"n\":null}"
        )
        for((name,text) in vectors) {
            val file=File(root,name);val bytes=text.toByteArray(Charsets.UTF_8)
            val legacy=AtomicFile(file);val output=legacy.startWrite();output.write(bytes);legacy.finishWrite(output)
            val state=CheckedAtomicState(file,{},JvmStateIo())
            val validate:(ByteArray)->Unit={require(it.contentEquals(bytes))}
            assertArrayEquals(bytes,state.read(validate))
            state.write(bytes,validate)
            assertArrayEquals(bytes,legacy.openRead().use{it.readBytes()})
            assertFalse(File(file.path+".new").exists());assertFalse(File(file.path+".bak").exists())
        }
        val line=File(root,"records.jsonl")
        val v1="{\"seq\":1,\"record_version\":1,\"message\":\"구버전\"}\n".toByteArray(Charsets.UTF_8)
        // Former appendBytes writer; new checked append consumes exact old length.
        line.appendBytes(v1)
        val append=CheckedAppendFile(line,{},JvmStateIo()::syncDirectory)
        assertEquals(v1.size.toLong(),append.completeLineBoundary().first)
        val v2="{\"seq\":2,\"record_version\":2,\"message\":\"새 버전\"}\n".toByteArray(Charsets.UTF_8)
        append.append(v1.size.toLong(),v2)
        assertArrayEquals(v1+v2,line.readBytes())
        assertEquals(listOf(1,2),line.readLines().map { org.json.JSONObject(it).getInt("seq") })
    }
}
