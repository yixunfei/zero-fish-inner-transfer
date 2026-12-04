package io.zeroinnerchat.zero_inner_chat

import java.io.IOException
import java.io.InputStream
import java.io.OutputStream

internal class ExportCopyException(val destinationRemoved: Boolean, cause: Exception) : IOException(cause)

internal fun copyDocumentExport(
    openSource: () -> InputStream?,
    openDestination: () -> OutputStream?,
    removeDestination: () -> Boolean,
) {
    try {
        val source = openSource() ?: throw IOException("Cannot read export source")
        source.use { input ->
            val destination = openDestination() ?: throw IOException("Cannot write export destination")
            destination.use { output -> input.copyTo(output, 64 * 1024) }
        }
    } catch (error: Exception) {
        val removed = try {
            removeDestination()
        } catch (_: Exception) {
            false
        }
        throw ExportCopyException(removed, error)
    }
}
