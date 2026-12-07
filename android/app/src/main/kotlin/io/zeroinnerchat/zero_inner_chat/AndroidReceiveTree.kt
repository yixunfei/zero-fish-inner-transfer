package io.zeroinnerchat.zero_inner_chat

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.database.Cursor
import android.net.Uri
import android.os.Environment
import android.os.ParcelFileDescriptor
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.FileOutputStream
import java.io.IOException
import java.util.UUID
import java.util.concurrent.Executor
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.SynchronousQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit

internal class AndroidReceiveTree(private val activity: Activity) {
    private val resolver = activity.contentResolver
    private val preferences = activity.getSharedPreferences("receive-tree-v1", Context.MODE_PRIVATE)
    private val worker = Executors.newSingleThreadExecutor()
    private val settings = Executors.newSingleThreadExecutor()
    // A stalled directory view must neither delay receiving nor queue more reads.
    private val listings = ThreadPoolExecutor(1, 1, 0L, TimeUnit.MILLISECONDS, SynchronousQueue())
    private var picker: MethodChannel.Result? = null
    private var stage: Stage? = null

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "receiveTreePick" -> pick(result)
            "receiveTreeGet" -> result.success(current()?.let(::describe))
            "receiveTreeDefault" -> run(result, settings) { useDefault() }
            "receiveTreeList" -> list(call, result)
            "receiveTreeDiscard" -> run(result) {
                // A cancelled stage still owns cleanup if the user changed directories.
                stage?.takeIf { it.tree.toString() == call.argument<String>("tree") && it.name == call.argument<String>("id") }
                    ?.let(::discard)
            }
            else -> run(result) { operate(call) }
        }
    }

    private fun selectedTree(call: MethodCall): Uri =
        current()?.takeIf { it.toString() == call.argument<String>("tree") }
            ?: throw IOException()

    private fun list(call: MethodCall, result: MethodChannel.Result) {
        try {
            run(result, listings) {
                val tree = selectedTree(call)
                listFiles(tree).also { if (current() != tree) throw IOException() }
            }
        } catch (_: RejectedExecutionException) {
            result.error("receive_tree_list_busy", "接收目录仍在读取，请稍后重试", null)
        }
    }

    private fun operate(call: MethodCall): Any? {
        val tree = selectedTree(call)
        return when (call.method) {
            "receiveTreeSpace" -> withProbe(tree) { file ->
                val stats = Os.fstatvfs(file.fd)
                stats.f_bavail * stats.f_frsize
            }
            "receiveTreeCleanup" -> if (stage == null) {
                directory(tree)
                removePending(tree)
            } else 0
            "receiveTreeStage" -> createStage(tree).name
            "receiveTreeWrite" -> {
                val file = requireStage(tree, call).writer ?: throw IOException()
                file.write(call.argument<ByteArray>("bytes") ?: throw IOException())
            }
            "receiveTreeFinish" -> finish(requireStage(tree, call))
            "receiveTreePublish" -> publish(requireStage(tree, call), call.argument<String>("name"))
            else -> throw IOException()
        }
    }

    @Suppress("DEPRECATION")
    private fun pick(result: MethodChannel.Result) {
        if (picker != null) {
            result.error("picker_busy", "系统目录选择器已打开", null)
            return
        }
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
            addFlags(GRANT_FLAGS or Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
            putExtra(Intent.EXTRA_LOCAL_ONLY, true)
            current()?.let { putExtra(DocumentsContract.EXTRA_INITIAL_URI, it) }
        }
        try {
            picker = result
            activity.startActivityForResult(intent, PICK_TREE)
        } catch (_: Exception) {
            picker = null
            result.error("no_picker", "无法打开系统目录选择器", null)
        }
    }

    fun onResult(code: Int, status: Int, intent: Intent?): Boolean {
        if (code != PICK_TREE) return false
        val result = picker ?: return true
        picker = null
        val tree = intent?.data
        if (status != Activity.RESULT_OK || tree == null) {
            result.success(null)
            return true
        }
        if (!isLocalTree(tree)) {
            result.error("not_local", "请选择此设备上的本地文件夹", null)
            return true
        }
        run(result) { select(tree, intent.flags) }
        return true
    }

    private fun select(tree: Uri, flags: Int): Map<String, String> {
        if (stage != null) throw IOException()
        val old = current()
        val modes = flags and GRANT_FLAGS
        if (modes != GRANT_FLAGS) throw IOException()
        resolver.takePersistableUriPermission(tree, modes)
        try {
            withProbe(tree) { }
            if (!preferences.edit().putString(TREE, tree.toString()).commit()) throw IOException()
        } catch (error: Exception) {
            if (tree != old) release(tree)
            throw error
        }
        if (old != null && old != tree) release(old)
        return describe(tree)
    }

    private fun useDefault() {
        val old = current() ?: return
        if (!preferences.edit().remove(TREE).commit()) throw IOException()
        // An old provider call may still be blocked. Retry its cleanup on reselection.
        releaseGrant(old)
    }

    private fun release(tree: Uri) {
        runCatching { removePending(tree) }
        releaseGrant(tree)
    }

    private fun releaseGrant(tree: Uri) {
        runCatching { resolver.releasePersistableUriPermission(tree, GRANT_FLAGS) }
    }

    private fun current(): Uri? = preferences.getString(TREE, null)?.let(Uri::parse)

    private fun isLocalTree(tree: Uri): Boolean {
        if (tree.scheme != "content" || !DocumentsContract.isTreeUri(tree) || tree.pathSegments.size != 2) return false
        return tree.authority == LOCAL_STORAGE || (tree.authority == DOWNLOADS &&
            DocumentsContract.getTreeDocumentId(tree).startsWith("raw:/"))
    }

    @Suppress("DEPRECATION") // Used only for the display label of a Downloads document ID.
    private fun describe(tree: Uri): Map<String, String> {
        val id = DocumentsContract.getTreeDocumentId(tree)
        val volume = id.substringBefore(':')
        if (tree.authority == DOWNLOADS) {
            val path = id.removePrefix("raw:").removePrefix(Environment.getExternalStorageDirectory().path + "/")
            return mapOf("tree" to tree.toString(), "label" to "内部共享存储 / $path")
        }
        val path = id.substringAfter(':', "")
        if (volume == "home") {
            val documents = if (path.isEmpty()) "Documents" else "Documents/$path"
            return mapOf("tree" to tree.toString(), "label" to "内部共享存储 / $documents")
        }
        val storage = if (volume == "primary") "内部共享存储" else "存储卷 $volume"
        return mapOf("tree" to tree.toString(), "label" to if (path.isEmpty()) storage else "$storage / $path")
    }

    private fun directory(tree: Uri): Uri {
        if (resolver.persistedUriPermissions.none { it.uri == tree && it.isReadPermission && it.isWritePermission }) {
            throw ReceiveTreePermissionException()
        }
        val uri = DocumentsContract.buildDocumentUriUsingTree(tree, DocumentsContract.getTreeDocumentId(tree))
        val entry = info(uri) ?: throw IOException()
        if (entry.mime != Document.MIME_TYPE_DIR || entry.flags and Document.FLAG_DIR_SUPPORTS_CREATE == 0) {
            throw IOException()
        }
        return uri
    }

    private fun <T> withProbe(tree: Uri, action: (FileOutputStream) -> T): T {
        val probe = createStage(tree)
        try {
            return action(probe.writer!!)
        } finally {
            discard(probe)
        }
    }

    private fun createStage(tree: Uri): Stage {
        if (stage != null) throw IOException()
        val parent = directory(tree)
        removePending(tree)
        val name = ".zero-${UUID.randomUUID().toString().replace("-", "")}.part"
        if (!preferences.edit().putString(pendingKey(tree), name).commit()) throw IOException()
        var uri: Uri? = null
        try {
            uri = DocumentsContract.createDocument(resolver, parent, "application/octet-stream", name)
                ?: throw IOException()
            val created = info(uri) ?: throw IOException()
            val required = Document.FLAG_SUPPORTS_RENAME or Document.FLAG_SUPPORTS_DELETE
            if (uri != childUri(tree, name) || created.name != name || created.flags and required != required) {
                throw IOException()
            }
            val fd = resolver.openFileDescriptor(uri, "w") ?: throw IOException()
            return Stage(tree, name, uri, ParcelFileDescriptor.AutoCloseOutputStream(fd)).also { stage = it }
        } catch (error: Exception) {
            if (uri != null) runCatching { DocumentsContract.deleteDocument(resolver, uri) }
            runCatching { removePending(tree) }
            throw error
        }
    }

    private fun requireStage(tree: Uri, call: MethodCall): Stage =
        stage?.takeIf { it.tree == tree && it.name == call.argument<String>("id") } ?: throw IOException()

    private fun finish(receiving: Stage) {
        val writer = receiving.writer ?: throw IOException()
        writer.fd.sync()
        writer.close()
        receiving.writer = null
    }

    private fun publish(receiving: Stage, name: String?): Map<String, String> {
        if (receiving.writer != null || name.isNullOrEmpty() || name.contains('/') || name.contains('\\')) {
            throw IOException()
        }
        val candidate = availableName(receiving.tree, name)
        val published = try {
            renameStagedDocument(
                rename = { DocumentsContract.renameDocument(resolver, receiving.uri, candidate) },
                isStillStaged = { pendingDocument(receiving.tree, receiving.name) != null },
            )
        } catch (error: UnconfirmedDocumentRename) {
            // The writer is closed. Leave only the original name registered for later cleanup.
            stage = null
            throw error
        }
        // After a rename the journal still refers only to the old staging name.
        preferences.edit().remove(pendingKey(receiving.tree)).apply()
        stage = null
        val savedName = try {
            DocumentsContract.getDocumentId(published).removePrefix(childPrefix(receiving.tree))
        } catch (error: IllegalArgumentException) {
            throw UnconfirmedDocumentRename(error)
        }
        return mapOf("source" to published.toString(), "name" to savedName)
    }

    private fun availableName(tree: Uri, name: String): String {
        // A raw Downloads document query can describe a path that does not exist.
        val occupied = withChildren(tree) { rows ->
            buildSet<String> {
                while (rows.moveToNext()) rows.getString(1)?.let { add(it) }
            }
        }
        if (name !in occupied) return name

        // The platform provider only checks a short sequence of numeric suffixes.
        val dot = name.lastIndexOf('.')
        val stem = if (dot >= 0) name.substring(0, dot) else name
        val extension = if (dot >= 0) name.substring(dot) else ""
        for (number in 1..10000) {
            val candidate = "$stem ($number)$extension"
            if (candidate !in occupied) return candidate
        }
        throw IOException()
    }

    private fun discard(receiving: Stage) {
        runCatching { receiving.writer?.close() }
        receiving.writer = null
        stage = null
        removePending(receiving.tree)
    }

    private fun pendingKey(tree: Uri) = "stage:$tree"

    private fun removePending(tree: Uri): Int {
        val key = pendingKey(tree)
        val name = preferences.getString(key, null) ?: return 0
        if (!PARTIAL.matches(name)) throw IOException()
        val uri = pendingDocument(tree, name)
        if (uri != null && !DocumentsContract.deleteDocument(resolver, uri)) throw IOException()
        preferences.edit().remove(key).apply()
        return if (uri != null) 1 else 0
    }

    private fun pendingDocument(tree: Uri, name: String): Uri? {
        val uri = childUri(tree, name)
        val id = DocumentsContract.getDocumentId(uri)
        return withChildren(tree) { rows ->
            // Downloads can return a row for a nonexistent document when queried by URI.
            while (rows.moveToNext()) {
                if (rows.getString(0) != id && rows.getString(1) != name) continue
                val item = entry(tree, rows)
                if (item.uri != uri || item.name != name || item.mime == Document.MIME_TYPE_DIR) {
                    throw IOException()
                }
                return@withChildren uri
            }
            null
        }
    }

    private fun childPrefix(tree: Uri): String {
        val parent = DocumentsContract.getTreeDocumentId(tree).trimEnd('/')
        return if (parent.endsWith(':')) parent else "$parent/"
    }

    private fun childUri(tree: Uri, name: String): Uri =
        DocumentsContract.buildDocumentUriUsingTree(tree, childPrefix(tree) + name)

    private fun childrenOf(tree: Uri): Uri =
        DocumentsContract.buildChildDocumentsUriUsingTree(tree, DocumentsContract.getTreeDocumentId(tree))

    private fun <T> withChildren(tree: Uri, read: (Cursor) -> T): T {
        val cursor = resolver.query(childrenOf(tree), PROJECTION, null, null, null) ?: throw IOException()
        return cursor.use(read)
    }

    private fun listFiles(tree: Uri): List<Map<String, String>> {
        directory(tree)
        return withChildren(tree) { cursor ->
            buildList {
                while (cursor.moveToNext()) {
                    val item = entry(tree, cursor)
                    if (item.mime != Document.MIME_TYPE_DIR && !PARTIAL.matches(item.name)) add(item.toWire())
                }
            }
        }
    }

    fun receivedDocument(uri: Uri): Entry {
        val tree = current() ?: throw IOException()
        if (uri.authority != tree.authority || !DocumentsContract.isDocumentUri(activity, uri) ||
            !DocumentsContract.isTreeUri(uri) || DocumentsContract.getTreeDocumentId(uri) != DocumentsContract.getTreeDocumentId(tree)) {
            throw IOException()
        }
        val prefix = childPrefix(tree)
        val id = DocumentsContract.getDocumentId(uri)
        if (!id.startsWith(prefix) || id.length == prefix.length || id.substring(prefix.length).contains('/')) {
            throw IOException()
        }
        val item = info(uri) ?: throw IOException()
        if (item.mime == Document.MIME_TYPE_DIR || PARTIAL.matches(item.name)) throw IOException()
        return item
    }

    private fun info(uri: Uri): Entry? =
        resolver.query(uri, PROJECTION, null, null, null)?.use { cursor ->
            if (cursor.moveToFirst()) entry(uri, cursor) else null
        }

    private fun entry(tree: Uri, cursor: Cursor) = Entry(
        DocumentsContract.buildDocumentUriUsingTree(tree, cursor.getString(0)),
        cursor.getString(1), cursor.getString(2), cursor.getInt(3),
    )

    private fun run(result: MethodChannel.Result, executor: Executor = worker, action: () -> Any?) {
        executor.execute {
            try {
                val value = action()
                result.success(if (value is Unit) null else value)
            } catch (_: UnconfirmedDocumentRename) {
                result.error("receive_tree_publish_unconfirmed", null, null)
            } catch (_: ReceiveTreePermissionException) {
                result.error("receive_tree_permission", "接收目录授权已失效，请重新选择接收目录", null)
            } catch (error: Exception) {
                val full = generateSequence<Throwable>(error) { it.cause }.any {
                    (it is ErrnoException && it.errno == OsConstants.ENOSPC) || it.message?.contains("ENOSPC") == true
                }
                if (full) result.error("disk_full", "接收位置空间不足", null)
                else result.error("receive_tree_io", "无法访问所选接收目录，请重新选择本地文件夹", null)
            }
        }
    }

    fun dispose() {
        if (worker.isShutdown) return
        picker?.success(null)
        picker = null
        listings.shutdown()
        settings.shutdown()
        worker.execute { stage?.let { runCatching { discard(it) } } }
        worker.shutdown()
    }

    internal data class Entry(val uri: Uri, val name: String, val mime: String, val flags: Int) {
        fun toWire() = mapOf("source" to uri.toString(), "name" to name)
    }

    private data class Stage(val tree: Uri, val name: String, val uri: Uri, var writer: FileOutputStream?)
    private class ReceiveTreePermissionException : IOException()

    private companion object {
        const val TREE = "tree"
        const val PICK_TREE = 17094
        const val LOCAL_STORAGE = "com.android.externalstorage.documents"
        const val DOWNLOADS = "com.android.providers.downloads.documents"
        const val GRANT_FLAGS = Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
        val PROJECTION = arrayOf(Document.COLUMN_DOCUMENT_ID, Document.COLUMN_DISPLAY_NAME, Document.COLUMN_MIME_TYPE, Document.COLUMN_FLAGS)
        val PARTIAL = Regex("^\\.zero-[0-9a-f]{32}\\.part$", RegexOption.IGNORE_CASE)
    }
}

internal class UnconfirmedDocumentRename(cause: Exception) : IOException(cause)

internal fun <T : Any> renameStagedDocument(rename: () -> T?, isStillStaged: () -> Boolean): T {
    try {
        return rename() ?: throw IOException("Document provider did not return the renamed file")
    } catch (error: Exception) {
        val stillStaged = try {
            isStillStaged()
        } catch (_: Exception) {
            false
        }
        if (stillStaged) throw error
        throw UnconfirmedDocumentRename(error)
    }
}
