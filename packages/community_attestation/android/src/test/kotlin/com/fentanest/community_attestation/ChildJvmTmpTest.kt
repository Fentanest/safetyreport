package com.fentanest.community_attestation

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.nio.file.Files

/** ChildJvmTmp removes only its own folder: links inside it are removed as links, never followed. */
class ChildJvmTmpTest {
    private fun entries(dir:File)=dir.walkTopDown().filter {it!=dir}.map {it.relativeTo(dir).path}.sorted().toList()

    @Test fun removesItsFolderWithoutFollowingLinksOrTouchingOthers() {
        val root=Files.createTempDirectory("child-jvm-tmp-test-").toFile()
        try {
            val owner=File(root,"owner").also {it.mkdirs()}
            File(owner,"jvm-tmp-not-mine").mkdirs();File(owner,"jvm-tmp-not-mine/marker").writeText("keep")
            val others=entries(owner)
            val outside=File(root,"outside").also {File(it,"dir").mkdirs()}
            File(outside,"dir/marker").writeText("keep");File(outside,"file-marker").writeText("keep")
            var used:File?=null
            ChildJvmTmp.use(owner) {folder ->
                used=folder
                assertEquals(owner,folder.parentFile)
                File(folder,"robolectric-nativeruntime1").mkdirs();File(folder,"robolectric-nativeruntime1/lib.so").writeBytes(ByteArray(4096))
                File(folder,"nested").mkdirs()
                Files.createSymbolicLink(File(folder,"nested/link-to-dir").toPath(),File(outside,"dir").toPath())
                Files.createSymbolicLink(File(folder,"link-to-file").toPath(),File(outside,"file-marker").toPath())
            }
            assertFalse(used!!.exists())
            assertEquals(others,entries(owner))
            assertEquals("keep",File(outside,"dir/marker").readText())
            assertEquals("keep",File(outside,"file-marker").readText())

            // A failing block: the folder is still removed and the same failure comes out.
            val failure=IllegalStateException("child failed")
            val thrown=try {ChildJvmTmp.use(owner) {folder ->used=folder;File(folder,"robolectric-no-test-yet1").mkdirs();throw failure};null}catch(e:IllegalStateException) {e}
            assertSame(failure,thrown)
            assertFalse(used!!.exists())
            assertEquals(others,entries(owner))
        }finally {
            ChildJvmTmp.removeTree(root.toPath())
        }
        assertTrue(!root.exists())
    }
}
