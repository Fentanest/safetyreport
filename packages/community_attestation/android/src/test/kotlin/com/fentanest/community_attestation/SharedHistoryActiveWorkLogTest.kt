package com.fentanest.community_attestation

import com.fentanest.app_file_storage.SharedHistoryCandidate
import java.io.File
import java.util.UUID
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [28], manifest = Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class SharedHistoryActiveWorkLogTest {
    @Test fun liveUploadBlocksUntilTheWriterFinishesOrRecoversIt() =
        RestartControlPortTest.World().use { world ->
            val loginEpoch = "b".repeat(64)
            AttestationRuntime.get(world.app).nextSequence(loginEpoch)
            val codes = JSONObject(world.app.assets.open("diagnostics-v1/codes.json").bufferedReader().use { it.readText() })
            val directory = File(world.root, "work_logs")
            fun writer() = NativeWorkLogStore(directory, codes, context = world.app)
            val logs = writer()
            val owner = UUID.randomUUID().toString()
            fun candidate() = CampaignControl.withSharedHistoryRead(world.app, null) { it.candidate }
            fun admitted() = assertTrue(candidate() is SharedHistoryCandidate.AbsentFamily)
            fun begin(category: String, stage: String) =
                logs.begin(owner, loginEpoch, null, category, stage, "2.7.14", "fixture")["execution_id"] as String

            val personal = begin("sync", "prepare_raw")
            admitted()
            val upload = begin("upload", "upload")
            assertEquals(SharedHistoryCandidate.Unknown, candidate())
            logs.finish(upload, "completed", obj("succeeded" to 1))
            admitted()
            logs.finish(personal, "completed", obj("succeeded" to 1))

            val interrupted = begin("upload", "upload")
            world.restart()
            assertEquals(SharedHistoryCandidate.Unknown, candidate())
            writer().metadata(owner)
            assertEquals(0, JSONObject(File(directory, "state.json").readText()).getJSONObject("active").length())
            assertTrue(directory.listFiles().orEmpty().filter { it.extension == "jsonl" }.any { file ->
                file.useLines { lines -> lines.any {
                    val record = JSONObject(it)
                    record.getString("execution_id") == interrupted &&
                        record.getJSONObject("row").getString("result_code") == "interrupted"
                } }
            })
            admitted()
        }
}
