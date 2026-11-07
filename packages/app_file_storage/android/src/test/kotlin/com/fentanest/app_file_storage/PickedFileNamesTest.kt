package com.fentanest.app_file_storage

import java.io.File
import org.junit.Assert.*
import org.junit.Test

class PickedFileNamesTest {
    @Test fun collisionNamesKeepDatabaseSidecarsAndDuplicateBasenamesDistinct() {
        val files = listOf("a.db", "a.db-wal", "a.db-shm", "x.json", "folder/x.json").map { File("/fixture/$it") }
        val names = planFileExportNames(files, setOf("a.db", "a (1).db-shm", "x.json"))
        assertEquals("a (2).db", names[files[0]])
        assertEquals("a (2).db-wal", names[files[1]])
        assertEquals("a (2).db-shm", names[files[2]])
        assertEquals("x (1).json", names[files[3]])
        assertEquals("x (2).json", names[files[4]])
        assertEquals(files.size, names.values.toSet().size)
    }
}
