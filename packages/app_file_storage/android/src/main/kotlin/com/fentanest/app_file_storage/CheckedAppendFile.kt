package com.fentanest.app_file_storage

import java.io.File
import java.io.RandomAccessFile

/** Byte IO only. pending_append/ACK/gap/retention and partial-tail decisions
 * stay in the business writer, under its existing writer lock throughout.
 * Retry never blindly appends twice; an observed-length mismatch is failure.
 */
class CheckedAppendFile internal constructor(
    private val file: File, private val proof: () -> Unit,
    private val directorySync: (File) -> Unit = AndroidStateIo::syncDirectory,
    private val step: (String) -> Unit = {},
) {
    private fun checkPath() { proof(); StoragePaths.within(file.parentFile!!,file) }
    /** Observe bytes only; the caller decides whether its partial tail may go. */
    fun completeLineBoundary():Pair<Long,Long> {
        checkPath()
        RandomAccessFile(file,"r").use { input ->
            val observed=input.length();var end=observed
            if(end>0) {input.seek(end-1);if(input.read()!=10) {
                while(end>0) {end--;input.seek(end);if(input.read()==10){end++;break}}
            }}
            proof();return observed to end
        }
    }
    /** Read bytes from the length observed by the caller under the writer lock. */
    fun readSlice(expectedLength: Long, offset: Long, size: Int): ByteArray {
        require(offset in 0..expectedLength && size >= 0 && size.toLong() <= expectedLength - offset)
        checkPath()
        require(file.isFile)
        return RandomAccessFile(file, "r").use { input ->
            check(input.length() == expectedLength) { "append_length_changed" }
            input.seek(offset)
            val bytes = ByteArray(size)
            input.readFully(bytes)
            proof()
            bytes
        }
    }
    fun sync() {
        checkPath();require(file.isFile)
        RandomAccessFile(file,"r").use {it.fd.sync()}
        directorySync(file.parentFile!!);proof()
    }
    fun append(expectedLength: Long, bytes: ByteArray) {
        require(expectedLength >= 0 && bytes.isNotEmpty()); checkPath()
        if (expectedLength > 0) check(file.isFile) { "append_input_missing" }
        RandomAccessFile(file,"rw").use { output ->
            check(output.length() == expectedLength) { "append_length_changed" }
            output.seek(expectedLength)
            output.write(bytes,0,bytes.size/2); step("append_half")
            output.write(bytes,bytes.size/2,bytes.size-bytes.size/2); step("appended")
            output.fd.sync(); step("synced")
        }
        directorySync(file.parentFile!!)
        RandomAccessFile(file,"r").use { input ->
            check(input.length() == expectedLength + bytes.size)
            input.seek(expectedLength);val actual=ByteArray(bytes.size);input.readFully(actual);check(actual.contentEquals(bytes))
        }
        proof()
    }
    /** Caller has inspected the pending tail before requesting this IO. */
    fun truncate(expectedLength: Long, length: Long) {
        require(length in 0..expectedLength);checkPath();require(file.isFile)
        RandomAccessFile(file,"rw").use { output ->
            check(output.length() == expectedLength) { "append_length_changed" }
            output.setLength(length);output.fd.sync()
        }
        directorySync(file.parentFile!!);check(file.length() == length);proof()
    }
}
