package io.zeroinnerchat.zero_inner_chat

import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayInputStream
import java.io.IOException
import java.io.InputStream
import java.util.concurrent.CompletableFuture
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class AndroidSourceReadersTest {
    @Test
    fun verifiesBeforeOpeningAndBeforeReportingEof() {
        val readers = AndroidSourceReaders()
        val changed = AtomicBoolean(true)
        val opened = AtomicBoolean(false)
        val bytes = byteArrayOf(1, 2)
        fun openChecked() = request { result ->
            readers.open(result, { if (changed.get()) throw IOException("Document changed") }) {
                opened.set(true)
                ByteArrayInputStream(bytes)
            }
        }
        try {
            assertTrue(openChecked().handle { _, error -> error is IOException }.await() == true)
            assertFalse(opened.get())
            changed.set(false)
            val handle = openChecked().await() as Int
            assertArrayEquals(bytes, request { readers.read(handle, it) }.await() as ByteArray)

            changed.set(true)
            assertTrue(request { readers.read(handle, it) }.handle { _, error -> error is IOException }.await() == true)
            request { readers.close(handle, it) }.await()

            val unchecked = request { result ->
                readers.open(result) { ByteArrayInputStream(bytes) }
            }.await() as Int
            assertArrayEquals(bytes, request { readers.read(unchecked, it) }.await() as ByteArray)
            assertArrayEquals(ByteArray(0), request { readers.read(unchecked, it) }.await() as ByteArray)
            request { readers.close(unchecked, it) }.await()
        } finally {
            readers.dispose()
        }
    }

    @Test
    fun independentReaderRemainsAvailableWhileAnotherReadIsStalled() {
        val readers = AndroidSourceReaders()
        val entered = CountDownLatch(1)
        val release = CountDownLatch(1)
        val closed = CountDownLatch(1)
        try {
            val stalled = request { result ->
                readers.open(result) {
                    object : InputStream() {
                        override fun read(): Int {
                            entered.countDown()
                            release.await()
                            return 17
                        }

                        override fun read(bytes: ByteArray, offset: Int, length: Int): Int {
                            bytes[offset] = read().toByte()
                            return 1
                        }

                        override fun close() { closed.countDown() }
                    }
                }
            }.await() as Int
            val pending = request { readers.read(stalled, it) }
            assertTrue(entered.await(3, TimeUnit.SECONDS))

            val bytes = byteArrayOf(4, 8, 15)
            fun openAvailable() = request { result ->
                readers.open(result) { ByteArrayInputStream(bytes) }
            }

            val next = openAvailable().await() as Int
            assertTrue(openAvailable().handle { _, error -> error is IOException }.await() == true)
            assertArrayEquals(bytes, request { readers.read(next, it) }.await() as ByteArray)
            request { readers.close(next, it) }.await()
            val reused = openAvailable().await() as Int
            assertArrayEquals(bytes, request { readers.read(reused, it) }.await() as ByteArray)
            request { readers.close(reused, it) }.await()
            assertTrue(!pending.isDone)

            release.countDown()
            assertArrayEquals(byteArrayOf(17), pending.await() as ByteArray)
            request { readers.close(stalled, it) }.await()
            assertTrue(closed.await(3, TimeUnit.SECONDS))
        } finally {
            release.countDown()
            readers.dispose()
        }
    }

    private fun request(call: (MethodChannel.Result) -> Unit): CompletableFuture<Any?> {
        val reply = CompletableFuture<Any?>()
        call(object : MethodChannel.Result {
            override fun success(result: Any?) { reply.complete(result) }
            override fun error(code: String, message: String?, details: Any?) {
                reply.completeExceptionally(IOException(message ?: code))
            }
            override fun notImplemented() { reply.completeExceptionally(UnsupportedOperationException()) }
        })
        return reply
    }

    private fun <T> CompletableFuture<T>.await(): T = get(3, TimeUnit.SECONDS)
}
