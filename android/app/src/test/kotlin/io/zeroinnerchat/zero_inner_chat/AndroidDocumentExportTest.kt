package io.zeroinnerchat.zero_inner_chat

import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.IOException
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertSame
import org.junit.Assert.assertThrows
import org.junit.Test

class AndroidDocumentExportTest {
    @Test
    fun successfulCopyPreservesBytesAndDoesNotRemoveDestination() {
        val bytes = ByteArray(131_073) { it.toByte() }
        val destination = ByteArrayOutputStream()
        copyDocumentExport(
            openSource = { ByteArrayInputStream(bytes) },
            openDestination = { destination },
            removeDestination = { throw AssertionError("Successful copy must not delete the destination") },
        )
        assertArrayEquals(bytes, destination.toByteArray())
    }

    @Test
    fun reportsWhetherDestinationWasRemovedAfterFailedClose() {
        val bytes = byteArrayOf(2, 3, 5)
        val failedClose = IOException("Cannot close destination")
        val cleanup = listOf<Pair<Boolean, () -> Boolean>>(
            true to { true },
            false to { false },
            false to { throw IOException("Cannot delete") },
        )
        for ((removed, remove) in cleanup) {
            val destination = object : ByteArrayOutputStream() {
                override fun close() { throw failedClose }
            }
            var attempts = 0
            val failure = assertThrows(ExportCopyException::class.java) {
                copyDocumentExport(
                    openSource = { ByteArrayInputStream(bytes) },
                    openDestination = { destination },
                    removeDestination = {
                        attempts++
                        remove()
                    },
                )
            }
            assertSame(failedClose, failure.cause)
            assertEquals(1, attempts)
            assertEquals(removed, failure.destinationRemoved)
            assertArrayEquals(bytes, destination.toByteArray())
        }
    }
}
