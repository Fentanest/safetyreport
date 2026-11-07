package com.fentanest.app_file_storage

import android.util.JsonReader
import android.util.JsonToken
import java.io.StringReader
import java.nio.ByteBuffer
import java.nio.charset.CodingErrorAction

/** Recovery must validate strict, complete UTF-8 JSON, not JSONTokener's lenient syntax. */
internal object JsonFiles {
    fun completeObject(bytes: ByteArray): Boolean = runCatching {
        val decoder = Charsets.UTF_8.newDecoder().onMalformedInput(CodingErrorAction.REPORT)
            .onUnmappableCharacter(CodingErrorAction.REPORT)
        val text = decoder.decode(ByteBuffer.wrap(bytes)).toString()
        JsonReader(StringReader(text)).use { reader ->
            reader.isLenient = false
            reader.beginObject()
            while (reader.hasNext()) { reader.nextName(); reader.skipValue() }
            reader.endObject()
            reader.peek() == JsonToken.END_DOCUMENT
        }
    }.getOrDefault(false)
}
