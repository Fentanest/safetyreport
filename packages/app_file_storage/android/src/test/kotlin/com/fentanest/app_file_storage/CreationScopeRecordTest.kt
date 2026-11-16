package com.fentanest.app_file_storage

import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import android.app.Application

/**
 * Gate-1 fixed resolver + format1 codec (optlink-4.9). Shared hardcoded
 * vectors with the Dart suite pin the cross-language decision by value.
 */
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class, sdk = [28])
class CreationScopeRecordTest {
    @Test fun keyMatchesSharedVector() {
        assertEquals(
            "8a349f42f2452fc968777b42c881a5009c50b531ee23e3f199286cf4d7a4feec",
            CreationScopeRecord.keyFor(
                "/data/data/com.fentanest.mysafetyreport/databases/community.db",
            ),
        )
        assertEquals(
            "900166bae0ec1ca9c1b90d829014792e82e9a8cd5026b2acffc8b53cbbb8e6e6",
            CreationScopeRecord.keyFor("/tmp/x.db"),
        )
    }

    @Test fun canonicalize_resolvesSymlinkedParentWithoutFile() {        // P1-2: 존재하는 부모를 풀고 basename을 붙인다. 파일 유무와 무관하게
        // 같은 키여야 한다(Dart와 동일 규칙).
        val base = java.nio.file.Files.createTempDirectory("creation-scope-canonical-")
        try {
            val real = java.nio.file.Files.createDirectory(base.resolve("real")).toFile()
            val link = base.resolve("link")
            java.nio.file.Files.createSymbolicLink(link, real.toPath())
            val target = java.io.File(link.toFile(), "c.db").absolutePath
            org.junit.Assert.assertFalse(java.io.File(target).exists())
            val before = CreationScopeRecord.canonicalize(target)
            java.io.File(target).writeText("x")
            val after = CreationScopeRecord.canonicalize(target)
            org.junit.Assert.assertEquals(before, after)
            org.junit.Assert.assertEquals(CreationScopeRecord.keyFor(before), CreationScopeRecord.keyFor(after))
        } finally {
            base.toFile().deleteRecursively()
        }
    }

    @Test fun missingParentDirectory_refusesWithoutInferredKey() {
        // P2-1: 부모가 없으면 폴백 키가 아니라 명시 거절이다.
        val base = java.nio.file.Files.createTempDirectory("creation-scope-noparent-")
        try {
            val target = base.resolve("late/a/b.db").toString()
            try {
                CreationScopeRecord.canonicalize(target)
                fail("missing parent must refuse")
            } catch (e: IllegalArgumentException) {
                assertEquals("creation_scope_no_parent", e.message)
            }
            // 부모를 만든 뒤에는 같은 규칙으로 키가 나온다.
            java.nio.file.Files.createDirectories(base.resolve("late/a"))
            val key = CreationScopeRecord.canonicalize(target)
            assertTrue(key.endsWith("late/a/b.db"))
        } finally {
            base.toFile().deleteRecursively()
        }
    }

    @Test fun familyNamesAreFixed() {
        assertEquals("8a34.creation-record.json", CreationScopeRecord.fileName("8a34"))
        assertEquals("8a34.creation-record.json.tmp", CreationScopeRecord.tmpName("8a34"))
        assertEquals("8a34.creation-record.json.bak", CreationScopeRecord.bakName("8a34"))
    }

    @Test fun roundTripAndStrictRejection() {
        val raw = CreationScopeRecord.encode(
            creationOperationId = "00000000-0000-4000-8000-000000000001",
            logicalStore = "/d/community.db",
            stage = "/d/community.db.publish-stage",
            dbUuid = "db-1",
            creator = "test-main",
            operation = "pre-choice-bootstrap",
        )
        val decoded = CreationScopeRecord.decode(raw)
        assertNotNull(decoded)
        assertEquals("00000000-0000-4000-8000-000000000001", decoded!!.creationOperationId)
        assertEquals("/d/community.db", decoded.logicalStore)
        assertEquals("/d/community.db.publish-stage", decoded.stage)
        assertEquals(null, decoded.installationId)
        assertEquals("original_creation", decoded.origin)
        assertEquals(1, decoded.revision)
        assertEquals("PREPARED", decoded.phase)
        assertNull(CreationScopeRecord.decode(null))
        assertNull(CreationScopeRecord.decode(""))
        assertNull(CreationScopeRecord.decode("not-json"))
        assertNull(CreationScopeRecord.decode("{\"format\":2}"))
        assertNull(CreationScopeRecord.decode("{\"format\":1,\"creationOperationId\":\"x\"}"))
        assertNull(CreationScopeRecord.decode(raw.replace("\"revision\":1", "\"revision\":\"1\"")))
        // Extra keys are rejected: versions move by format only.
        assertNull(CreationScopeRecord.decode(raw.replaceFirst("}", ",\"unknownFuture\":1}")))
    }

    @Test fun intakeDigestRoundTripAndTwelveKeyRejection() {
        // 입양 record(13키): digest가 있으면 묶이고 없으면(genesis) null이다.
        val digest = "ab".repeat(32)
        val adopted = CreationScopeRecord.encode(
            creationOperationId = "11111111-1111-4111-8111-111111111111",
            logicalStore = "/d/community.db",
            stage = "/d/community.db.publish-stage",
            dbUuid = "22222222-2222-4222-8222-222222222222",
            creator = "legacy-adoption",
            operation = "legacy_empty_exception",
            origin = "legacy_empty_exception",
            intakeDigest = digest,
        )
        val decoded = CreationScopeRecord.decode(adopted)
        assertNotNull(decoded)
        assertEquals(digest, decoded!!.intakeDigest)
        assertEquals("legacy_empty_exception", decoded.origin)
        // genesis record: digest null로 라운드트립한다.
        val genesis = CreationScopeRecord.encode(
            creationOperationId = "00000000-0000-4000-8000-000000000001",
            logicalStore = "/d/community.db",
            stage = "/d/community.db.publish-stage",
            dbUuid = "db-1",
            creator = "test-main",
            operation = "pre-choice-bootstrap",
        )
        assertNull(CreationScopeRecord.decode(genesis)!!.intakeDigest)
        // 빈 digest는 파손이다.
        assertNull(CreationScopeRecord.decode(adopted.replace("\"intakeDigest\":\"$digest\"", "\"intakeDigest\":\"\"")))
        // 12키(구 genesis 모양)는 새 형식에서 파손이다: 키 집합이 정확해야 한다.
        assertNull(CreationScopeRecord.decode(genesis.replace(",\"intakeDigest\":null", "")))
    }

    /** Dart·Kotlin 공유 vector: 같은 파일(test/fixtures/creation_scope_record_format1_vectors.json)의
     * 13키 record 바이트를 두 언어가 같은 값으로 단언한다(Dart creation_scope_record_test.dart). */
    private fun sharedVectors(): org.json.JSONObject {
        val root = generateSequence(java.io.File(System.getProperty("user.dir")!!)) { it.parentFile }
            .first { java.io.File(it, "test/fixtures/creation_scope_record_format1_vectors.json").isFile }
        return org.json.JSONObject(java.io.File(root, "test/fixtures/creation_scope_record_format1_vectors.json").readText())
    }

    private fun org.json.JSONObject.str(key: String): String? = if (isNull(key)) null else getString(key)

    @Test fun sharedFormat1Vectors() {
        val records = sharedVectors().getJSONArray("records")
        assertTrue(records.length() > 0)
        for (n in 0 until records.length()) {
            val r = records.getJSONObject(n)
            val name = r.getString("name")
            val f = r.getJSONObject("fields")
            val encoded = CreationScopeRecord.encode(
                creationOperationId = f.getString("creationOperationId"),
                logicalStore = f.getString("logicalStore"),
                stage = f.getString("stage"),
                dbUuid = f.getString("dbUuid"),
                creator = f.getString("creator"),
                operation = f.getString("operation"),
                installationId = f.str("installationId"),
                origin = f.getString("origin"),
                revision = f.getInt("revision"),
                phase = f.getString("phase"),
                activation = f.str("activation"),
                intakeDigest = f.str("intakeDigest"),
            )
            assertEquals(name, r.getString("encoded"), encoded)
            val decoded = CreationScopeRecord.decode(r.getString("encoded"))
            assertNotNull(name, decoded)
            assertEquals(
                name,
                CreationScopeRecord.Record(
                    f.getString("creationOperationId"), f.getString("logicalStore"), f.getString("stage"),
                    f.getString("dbUuid"), f.getString("creator"), f.getString("operation"),
                    f.str("installationId"), f.getString("origin"), f.getInt("revision"),
                    f.getString("phase"), f.str("activation"), f.str("intakeDigest"),
                ),
                decoded,
            )
        }
        val rejected = sharedVectors().getJSONArray("rejected")
        val names = (0 until rejected.length()).map { rejected.getJSONObject(it).getString("name") }
        assertTrue(names.contains("twelve_key_without_intakeDigest"))
        for (n in 0 until rejected.length()) {
            val r = rejected.getJSONObject(n)
            assertNull(r.getString("name"), CreationScopeRecord.decode(r.getString("raw")))
        }
    }
}
