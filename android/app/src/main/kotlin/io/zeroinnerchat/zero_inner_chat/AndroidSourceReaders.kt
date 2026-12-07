package io.zeroinnerchat.zero_inner_chat

import io.flutter.plugin.common.MethodChannel
import java.io.IOException
import java.io.InputStream
import java.util.concurrent.Executors

internal class AndroidSourceReaders {
    // A timed-out provider call may still be running. Keep a second reader
    // available for the next file and bound the number of outstanding sources.
    private val workers = List(2) { SourceWorker() }
    private var nextHandle = 1
    private var disposed = false

    @Synchronized
    fun open(result: MethodChannel.Result, verify: (() -> Unit)? = null, openStream: () -> InputStream?) {
        val worker = workers.firstOrNull { it.handle == null }
        if (disposed || worker == null) {
            result.error("document_io", "文件读取暂不可用，请稍后重试", null)
            return
        }
        val handle = nextHandle++
        worker.handle = handle
        worker.run(result) {
            try {
                verify?.invoke()
                worker.stream = openStream() ?: throw IOException()
                worker.verify = verify
                handle
            } catch (error: Exception) {
                release(worker)
                throw error
            }
        }
    }

    @Synchronized
    fun read(handle: Int?, result: MethodChannel.Result) {
        val worker = find(handle)
        if (worker == null) {
            result.error("document_io", "无法读取系统文档，请重新选择该文件", null)
            return
        }
        worker.run(result) {
            val stream = worker.stream ?: throw IOException()
            val bytes = ByteArray(256 * 1024)
            val count = stream.read(bytes)
            if (count < 0) {
                worker.verify?.invoke()
                ByteArray(0)
            } else if (count == bytes.size) bytes else bytes.copyOf(count)
        }
    }

    @Synchronized
    fun close(handle: Int?, result: MethodChannel.Result) {
        val worker = find(handle)
        if (worker == null) {
            result.success(null)
            return
        }
        worker.closing = true
        worker.run(result) {
            try {
                worker.closeStream()
                null
            } finally {
                release(worker)
            }
        }
    }

    @Synchronized
    fun dispose() {
        if (disposed) return
        disposed = true
        for (worker in workers) {
            if (worker.handle != null) {
                worker.executor.execute { runCatching { worker.closeStream() } }
            }
            worker.executor.shutdown()
        }
    }

    private fun find(handle: Int?): SourceWorker? =
        if (disposed || handle == null) null else workers.firstOrNull { it.handle == handle && !it.closing }

    @Synchronized
    private fun release(worker: SourceWorker) {
        worker.handle = null
        worker.closing = false
    }

    private class SourceWorker {
        val executor = Executors.newSingleThreadExecutor()
        // Reservation is guarded by the reader registry. Only this worker touches the stream.
        var handle: Int? = null
        var closing = false
        var stream: InputStream? = null
        var verify: (() -> Unit)? = null

        fun run(result: MethodChannel.Result, action: () -> Any?) {
            executor.execute {
                try {
                    result.success(action())
                } catch (_: Exception) {
                    result.error("document_io", "无法读取系统文档，请重新选择该文件", null)
                }
            }
        }

        fun closeStream() {
            val input = stream
            stream = null
            verify = null
            input?.close()
        }
    }
}
