package com.fentanest.app_file_storage

/**
 * A call on `com.fentanest.app_file_storage/files` whose arguments do not have the shape its method requires.
 * Typed (code CHANNEL_ARGUMENTS), names only the method and the key — never a value.
 * S20 device defect: a null argument used to be cast to Map and surface as a bare FILE_STORAGE.
 */
class ChannelArgumentsInvalid(val method: String, val key: String) :
    IllegalArgumentException("channel_arguments:$method:$key")

/** The argument map of a method that requires one; anything else is [ChannelArgumentsInvalid]. */
fun requireArgumentMap(method: String, arguments: Any?): Map<*, *> =
    arguments as? Map<*, *> ?: throw ChannelArgumentsInvalid(method, "<map>")
