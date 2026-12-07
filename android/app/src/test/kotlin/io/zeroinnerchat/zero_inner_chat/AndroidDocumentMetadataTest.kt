package io.zeroinnerchat.zero_inner_chat

import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class AndroidDocumentMetadataTest {
    @Test
    fun stalledLookupIsOmittedAndLaterDocumentsRetainTheirOrder() {
        val metadata = AndroidDocumentMetadata(fileTimeoutMillis = 250, batchTimeoutMillis = 2_000)
        val started = CountDownLatch(1)
        val release = CountDownLatch(1)
        try {
            var unavailable = 0
            val found = metadata.collect(listOf("first", "slow", "broken", "last"), onUnavailable = { unavailable++ }) { key ->
                when (key) {
                    "slow" -> {
                        started.countDown()
                        release.await()
                        99
                    }
                    "broken" -> throw IllegalStateException("Provider unavailable")
                    else -> key.length
                }
            }
            assertEquals(0L, started.count)
            assertEquals(1L, release.count)
            assertEquals(listOf("first" to 5, "last" to 4), found)
            assertEquals(1, unavailable)
            assertEquals(listOf("later" to 7), metadata.collect(listOf("later")) { 7 })
        } finally {
            release.countDown()
            metadata.dispose()
        }
    }

    @Test
    fun timeoutsDoNotFreeWorkersWhoseProviderCallsAreStillRunning() {
        val metadata = AndroidDocumentMetadata(
            fileTimeoutMillis = 200, batchTimeoutMillis = 750, maxQueries = 2,
        )
        val release = CountDownLatch(1)
        val completed = CountDownLatch(2)
        val started = AtomicInteger()
        try {
            val found = metadata.collect((1..10).toList()) { key ->
                started.incrementAndGet()
                release.await()
                completed.countDown()
                key
            }
            assertTrue(found.isEmpty())
            assertEquals(2, started.get())
            assertEquals(2L, completed.count)
            release.countDown()
            assertTrue(completed.await(3, TimeUnit.SECONDS))
            assertEquals(listOf("recovered" to 11), metadata.collect(listOf("recovered")) { 11 })
            assertEquals(2, started.get())
        } finally {
            release.countDown()
            metadata.dispose()
        }
    }

    @Test
    fun discardingImportReleasesItsCollectorAndSkipsRemainingDocuments() {
        val metadata = AndroidDocumentMetadata(maxQueries = 2)
        val caller = Executors.newSingleThreadExecutor()
        val cancellation = AndroidDocumentMetadata.Cancellation()
        val started = CountDownLatch(1)
        val release = CountDownLatch(1)
        val finished = CountDownLatch(1)
        val calls = AtomicInteger()
        try {
            val old = caller.submit<List<Pair<Int, Int>>> {
                metadata.collect(listOf(1, 2, 3), cancellation) { key ->
                    calls.incrementAndGet()
                    started.countDown()
                    try {
                        release.await()
                        key
                    } finally {
                        finished.countDown()
                    }
                }
            }
            assertTrue(started.await(2, TimeUnit.SECONDS))
            cancellation.cancel()
            assertTrue(old.get(1, TimeUnit.SECONDS).isEmpty())
            assertTrue(metadata.collect(listOf(4), cancellation) { calls.incrementAndGet() }.isEmpty())
            val fresh = caller.submit<List<Pair<Int, Int>>> { metadata.collect(listOf(5)) { it } }
            assertEquals(listOf(5 to 5), fresh.get(1, TimeUnit.SECONDS))
            assertEquals(1, calls.get())
            assertEquals(1L, finished.count)
        } finally {
            release.countDown()
            caller.shutdownNow()
            metadata.dispose()
        }
    }

    @Test
    fun cancellationKeepsAProviderWorkerOccupiedUntilTheCallReturns() {
        val metadata = AndroidDocumentMetadata(fileTimeoutMillis = 500, maxQueries = 1)
        val caller = Executors.newSingleThreadExecutor()
        val cancellation = AndroidDocumentMetadata.Cancellation()
        val started = CountDownLatch(1)
        val release = CountDownLatch(1)
        val finished = CountDownLatch(1)
        val otherCalls = AtomicInteger()
        try {
            val old = caller.submit<List<Pair<Int, Int>>> {
                metadata.collect(listOf(1), cancellation) { key ->
                    started.countDown()
                    release.await()
                    finished.countDown()
                    key
                }
            }
            assertTrue(started.await(2, TimeUnit.SECONDS))
            cancellation.cancel()
            assertTrue(old.get(1, TimeUnit.SECONDS).isEmpty())
            assertTrue(metadata.collect(listOf(2)) { otherCalls.incrementAndGet() }.isEmpty())
            assertEquals(0, otherCalls.get())
            assertEquals(1L, finished.count)

            release.countDown()
            assertTrue(finished.await(2, TimeUnit.SECONDS))
            assertEquals(listOf(3 to 3), metadata.collect(listOf(3)) { it })
        } finally {
            release.countDown()
            caller.shutdownNow()
            metadata.dispose()
        }
    }

    @Test
    fun batchDeadlineStopsLookingUpRemainingDocuments() {
        val metadata = AndroidDocumentMetadata(fileTimeoutMillis = 2_000, batchTimeoutMillis = 250)
        val started = AtomicInteger()
        val release = CountDownLatch(1)
        try {
            val found = metadata.collect((1..5).toList()) { key ->
                started.incrementAndGet()
                release.await()
                key
            }
            assertTrue(found.isEmpty())
            assertEquals(1, started.get())
        } finally {
            release.countDown()
            metadata.dispose()
        }
    }
}
