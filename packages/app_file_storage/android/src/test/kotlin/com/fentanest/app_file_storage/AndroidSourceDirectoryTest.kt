package com.fentanest.app_file_storage

import android.os.ParcelFileDescriptor
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import android.system.StructStat
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertSame
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements
import java.io.File
import java.io.FileDescriptor
import java.io.FileInputStream
import java.io.IOException

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [24, 33], shadows = [ShadowRecoveryOs::class, ShadowRecoveryParcel::class])
class AndroidSourceDirectoryTest {
    @get:Rule val folder = TemporaryFolder()

    @Test fun rootAndChildHaveDirectoryAndNofollowFlags() {
        ShadowRecoveryOs.prepare(folder.newFile())
        AndroidSourceDirectory.open(File("/test-root")).use { root ->
            root.directory("child", root.stat("child")!!).close()
        }
        val expected = OsConstants.O_NOFOLLOW or OsConstants.O_CLOEXEC or 0x10000
        assertEquals(listOf(expected, expected), ShadowRecoveryOs.opens.map { it.flags })
    }

    @Test fun leafRawDescriptorStaysOpenThroughStreamCloseAndSecondStat() {
        ShadowRecoveryOs.prepare(folder.newFile().apply { writeText("payload") })
        AndroidSourceDirectory.open(File("/test-root")).use { root ->
            lateinit var duplicate: FileDescriptor
            val value = root.read("leaf", root.stat("leaf")!!) { stream ->
                duplicate = (stream as FileInputStream).fd
                val raw = ShadowRecoveryOs.opens.last().descriptor
                assertTrue(raw.valid())
                stream.readBytes().decodeToString()
            }
            assertEquals("payload", value)
            assertFalse(duplicate.valid())
            val leaf = ShadowRecoveryOs.opens.last()
            assertEquals(OsConstants.O_NOFOLLOW or OsConstants.O_CLOEXEC or OsConstants.O_NONBLOCK, leaf.flags)
            assertEquals(listOf("fstat", "fstat", "close"), leaf.events)
            assertTrue(leaf.descriptor !== duplicate)
            assertFalse(leaf.descriptor.valid())
        }
    }

    @Test fun leafClosedOnceWhenReaderThrows() {
        ShadowRecoveryOs.prepare(folder.newFile())
        AndroidSourceDirectory.open(File("/test-root")).use { root ->
            lateinit var duplicate: FileDescriptor
            val failure = IOException("injected read")
            assertSame(failure, assertThrows(IOException::class.java) {
                root.read("leaf", root.stat("leaf")!!) { stream ->
                    duplicate = (stream as FileInputStream).fd
                    throw failure
                }
            })
            assertFalse(duplicate.valid())
            assertEquals(listOf("fstat", "close"), ShadowRecoveryOs.opens.last().events)
            assertFalse(ShadowRecoveryOs.opens.last().descriptor.valid())
        }
    }
}

/** Execute the Android backend with close-sensitive host descriptors and recorded OS calls. */
@Implements(Os::class)
class ShadowRecoveryOs {
    companion object {
        data class Open(val owner: ParcelFileDescriptor, val path: String, val flags: Int) {
            val descriptor: FileDescriptor = owner.fileDescriptor
            val events = mutableListOf<String>()
        }

        private lateinit var source: File
        val opens = mutableListOf<Open>()

        fun prepare(file: File) {
            opens.clear()
            source = file
        }

        @JvmStatic
        fun duplicate(fd: FileDescriptor): ParcelFileDescriptor {
            if (!fd.valid()) throw IOException("duplicate of closed descriptor")
            return ParcelFileDescriptor.open(source, ParcelFileDescriptor.MODE_READ_ONLY)
        }

        @JvmStatic @Implementation
        fun open(path: String, flags: Int, mode: Int): FileDescriptor {
            val handle = ParcelFileDescriptor.open(source, ParcelFileDescriptor.MODE_READ_ONLY)
            return Open(handle, path, flags).also(opens::add).descriptor
        }

        @JvmStatic @Implementation
        fun lstat(path: String): StructStat {
            val isLeaf = path.endsWith("/leaf")
            val mode = if (isLeaf) OsConstants.S_IFREG else OsConstants.S_IFDIR
            return StructStat(1, if (isLeaf) 2 else 1, mode, 1, 1, 1, 0, source.length(), 0, 1, 1, 0, 0)
        }

        @JvmStatic @Implementation
        fun fstat(fd: FileDescriptor): StructStat {
            if (!fd.valid()) throw ErrnoException("fstat", OsConstants.EBADF)
            val raw = opens.singleOrNull { it.descriptor === fd }
            raw?.events?.add("fstat")
            return lstat(raw?.path ?: "/test-root")
        }

        @JvmStatic @Implementation
        fun close(fd: FileDescriptor) {
            if (!fd.valid()) throw ErrnoException("close", OsConstants.EBADF)
            val raw = opens.single { it.descriptor === fd }
            raw.events.add("close")
            raw.owner.close()
        }
    }
}
