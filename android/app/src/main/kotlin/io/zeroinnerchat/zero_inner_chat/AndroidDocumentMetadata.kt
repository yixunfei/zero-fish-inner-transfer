package io.zeroinnerchat.zero_inner_chat

import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.CancellationException
import java.util.concurrent.ExecutionException
import java.util.concurrent.FutureTask
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException

internal class AndroidDocumentMetadata(
    private val fileTimeoutMillis: Long = 3_000,
    private val batchTimeoutMillis: Long = 12_000,
    maxQueries: Int = 4,
) {
    private val pool = ThreadPoolExecutor(
        maxQueries, maxQueries, 30, TimeUnit.SECONDS, ArrayBlockingQueue(1),
    ).apply { allowCoreThreadTimeOut(true) }

    // Provider calls can outlive their deadlines. All callers share this worker limit.
    fun <Key, Info : Any> collect(
        keys: List<Key>,
        cancellation: Cancellation? = null,
        onUnavailable: (() -> Unit)? = null,
        lookup: (Key) -> Info?,
    ): List<Pair<Key, Info>> {
        val deadline = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(batchTimeoutMillis)
        val fileLimit = TimeUnit.MILLISECONDS.toNanos(fileTimeoutMillis)
        val found = mutableListOf<Pair<Key, Info>>()
        for (key in keys) {
            val remaining = deadline - System.nanoTime()
            if (Thread.currentThread().isInterrupted || cancellation?.cancelled == true) break
            if (remaining <= 0) {
                onUnavailable?.invoke()
                break
            }
            val info = query(minOf(remaining, fileLimit), cancellation, onUnavailable) { lookup(key) }
            if (info != null) found += key to info
        }
        return found
    }

    private fun <Info> query(
        waitNanos: Long, cancellation: Cancellation?, onUnavailable: (() -> Unit)?, lookup: () -> Info?,
    ): Info? {
        val pending = FutureTask<Info?> {
            if (cancellation?.cancelled == true) null else lookup()
        }
        if (cancellation?.track(pending) == false) return null
        return try {
            pool.execute(pending)
            pending.get(waitNanos, TimeUnit.NANOSECONDS)
        } catch (_: RejectedExecutionException) {
            onUnavailable?.invoke()
            null
        } catch (_: CancellationException) {
            null
        } catch (_: TimeoutException) {
            onUnavailable?.invoke()
            null
        } catch (_: ExecutionException) {
            null
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
            null
        } finally {
            // A released caller must not make a still-running provider call free a worker.
            if (pending.cancel(false) || pending.isCancelled) pool.remove(pending)
            cancellation?.finish(pending)
        }
    }

    class Cancellation {
        @Volatile var cancelled = false
            private set
        private val pending = mutableSetOf<FutureTask<*>>()

        @Synchronized
        fun track(task: FutureTask<*>): Boolean {
            if (cancelled) return false
            pending.add(task)
            return true
        }

        @Synchronized
        fun finish(task: FutureTask<*>) {
            pending.remove(task)
        }

        @Synchronized
        fun cancel() {
            cancelled = true
            pending.forEach { it.cancel(false) }
            pending.clear()
        }
    }

    fun dispose() {
        pool.shutdownNow()
    }
}
