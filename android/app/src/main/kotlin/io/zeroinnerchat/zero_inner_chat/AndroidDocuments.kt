package io.zeroinnerchat.zero_inner_chat

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.database.Cursor
import android.net.Uri
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.util.concurrent.Executors

internal class AndroidDocuments(
    private val activity: Activity,
    private val receiveTree: AndroidReceiveTree,
    private val shareReady: () -> Unit,
) {
    private val resolver = activity.contentResolver
    private val imports = Executors.newSingleThreadExecutor()
    private val exports = Executors.newSingleThreadExecutor()
    private val metadata = AndroidDocumentMetadata()
    private val readers = AndroidSourceReaders()
    private var picker: PendingPick? = null
    private var receivedLookup: ReceivedLookup? = null
    private var pendingExport: Export? = null
    @Volatile private var exportInProgress = false
    private val shares = ArrayDeque<PendingShare>()
    private var importCancellation = AndroidDocumentMetadata.Cancellation()

    fun pick(result: MethodChannel.Result, mediaOnly: Boolean = false) {
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
            putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
            putExtra(Intent.EXTRA_LOCAL_ONLY, true)
            if (mediaOnly) putExtra(Intent.EXTRA_MIME_TYPES, arrayOf("image/*", "video/*"))
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        requestImport(intent, result, "系统没有可用的文件选择器")
    }

    fun recordVideo(result: MethodChannel.Result) = requestImport(
        Intent(MediaStore.ACTION_VIDEO_CAPTURE).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION),
        result,
        "系统没有可用的视频录制应用",
    )

    fun pickWallpaper(result: MethodChannel.Result) = requestImport(
        Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "image/*"
            putExtra(Intent.EXTRA_LOCAL_ONLY, true)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        },
        result,
        "系统没有可用的图片选择器",
    )

    fun pickSendFolder(result: MethodChannel.Result) = requestImport(
        Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION),
        result,
        "系统没有可用的文件夹选择器",
        folder = true,
    )

    @Suppress("DEPRECATION")
    private fun requestImport(intent: Intent, result: MethodChannel.Result, unavailable: String, folder: Boolean = false) {
        if (picker != null) {
            result.error("picker_busy", "已有文件选择或录制任务正在运行", null)
            return
        }
        try {
            picker = PendingPick(result, importCancellation, folder)
            activity.startActivityForResult(intent, PICK_FILES)
        } catch (_: ActivityNotFoundException) {
            picker = null
            result.error("no_picker", unavailable, null)
        } catch (_: SecurityException) {
            picker = null
            result.error("picker_permission", "系统不允许访问所选媒体应用", null)
        }
    }

    fun onResult(code: Int, status: Int, intent: Intent?): Boolean {
        if (code == SAVE_FILE) {
            finishExport(status, intent?.data)
            return true
        }
        if (code != PICK_FILES) return false
        val request = picker ?: return true
        picker = null
        if (status != Activity.RESULT_OK || intent == null || request.cancellation.cancelled) {
            request.result.success(null)
        } else if (request.folder) {
            archiveFolder(intent.data, request)
        } else {
            describeImport(
                request.result, clipUris(intent) + listOfNotNull(intent.data), null, request.cancellation,
            )
        }
        return true
    }

    private fun archiveFolder(tree: Uri?, request: PendingPick) {
        imports.execute {
            try {
                if (tree == null || request.cancellation.cancelled) {
                    request.result.success(null)
                } else {
                    val archive = AndroidFolderArchive(resolver, File(activity.filesDir, "outgoing-folders")) {
                        request.cancellation.cancelled
                    }.build(tree)
                    request.result.success(archive)
                }
            } catch (error: Exception) {
                if (request.cancellation.cancelled) request.result.success(null)
                else request.result.error(
                    "folder_archive",
                    if (error is IOException) error.message ?: "无法打包所选文件夹" else "无法打包所选文件夹",
                    null,
                )
            }
        }
    }

    @Suppress("DEPRECATION")
    fun acceptShare(intent: Intent) {
        val fromExtras = when (intent.action) {
            Intent.ACTION_SEND -> listOfNotNull(intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM))
            Intent.ACTION_SEND_MULTIPLE ->
                intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM).orEmpty()
            else -> return
        }
        val uris = clipUris(intent) + fromExtras
        val text = intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString()
        if (shares.size == 4) shares.removeFirst()
        shares.addLast(PendingShare(uris, text))
        shareReady()
    }

    fun takeShare(result: MethodChannel.Result) {
        val share = shares.removeFirstOrNull()
        if (share == null) {
            result.success(null)
            return
        }
        describeImport(result, share.uris, share.text, importCancellation)
    }

    fun discardPendingImports() {
        importCancellation.cancel()
        importCancellation = AndroidDocumentMetadata.Cancellation()
        shares.clear()
    }

    fun open(source: String?, lastModified: Long?, result: MethodChannel.Result) {
        val uri = source?.let(Uri::parse)?.takeIf { it.scheme == "content" && !it.authority.isNullOrEmpty() }
        val verify: (() -> Unit)? = if (uri != null && lastModified != null) {
            { if (readLastModified(uri) != lastModified) throw IOException("Document changed") }
        } else null
        readers.open(result, verify) { uri?.let(resolver::openInputStream) }
    }

    fun read(handle: Int?, result: MethodChannel.Result) = readers.read(handle, result)

    fun close(handle: Int?, result: MethodChannel.Result) = readers.close(handle, result)

    fun view(path: String?, lookupId: Long?, result: MethodChannel.Result) = withReceivedFile(path, lookupId, result) { file ->
        try {
            activity.startActivity(Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(file.uri, file.mime)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            })
            result.success(null)
        } catch (_: ActivityNotFoundException) {
            result.error("no_viewer", "设备上没有能查看此类文件的应用", null)
        } catch (_: Exception) {
            result.error("view_failed", "无法打开此接收文件", null)
        }
    }

    @Suppress("DEPRECATION")
    fun saveAs(path: String?, lookupId: Long?, result: MethodChannel.Result) = withReceivedFile(path, lookupId, result) { file ->
        exportInProgress = true
        try {
            val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = file.mime
                putExtra(Intent.EXTRA_TITLE, file.name)
            }
            pendingExport = Export(file, result)
            activity.startActivityForResult(intent, SAVE_FILE)
        } catch (_: Exception) {
            pendingExport = null
            exportInProgress = false
            result.error("export_failed", "无法打开文件另存窗口", null)
        }
    }

    fun cancelReceivedLookup(id: Long?) {
        if (id == null) return
        receivedLookup?.takeIf { it.id == id }?.let(::cancelReceivedLookup)
    }

    private fun cancelReceivedLookup(operation: ReceivedLookup) {
        receivedLookup = null
        operation.cancellation.cancel()
        operation.result.success(null)
    }

    private fun withReceivedFile(
        path: String?, lookupId: Long?, result: MethodChannel.Result, ready: (ReceivedDocument) -> Unit,
    ) {
        if (receivedLookup != null || exportInProgress) {
            result.error("received_file_busy", "已有接收文件正在处理", null)
            return
        }
        val operation = ReceivedLookup(lookupId, result)
        receivedLookup = operation
        exports.execute {
            var timedOutOrBusy = false
            val file = metadata.collect(listOf(path), operation.cancellation,
                onUnavailable = { timedOutOrBusy = true }, lookup = ::receivedFile).firstOrNull()?.second
            activity.runOnUiThread {
                if (receivedLookup !== operation) return@runOnUiThread
                receivedLookup = null
                if (!activity.hasWindowFocus()) {
                    result.error("received_file_unfocused", "操作已中断，请回到应用后重试", null)
                } else if (timedOutOrBusy) {
                    result.error("received_file_timeout", "系统文件查询未能及时完成，请稍后重试", null)
                } else if (file == null) {
                    result.error("received_file_unavailable", "无法读取此接收文件，请检查文件和接收目录", null)
                } else {
                    ready(file)
                }
            }
        }
    }

    private fun finishExport(status: Int, uri: Uri?) {
        val operation = pendingExport ?: return
        pendingExport = null
        if (status != Activity.RESULT_OK || uri == null) {
            exportInProgress = false
            operation.result.success(null)
            return
        }
        if (sameDocument(operation.file.uri, uri)) {
            exportInProgress = false
            operation.result.error("export_same_document", "请为另存选择其他位置或文件名", null)
            return
        }
        exports.execute {
            val saved = try {
                copyDocumentExport(
                    openSource = { resolver.openInputStream(operation.file.uri) },
                    openDestination = { resolver.openOutputStream(uri) },
                    removeDestination = { DocumentsContract.deleteDocument(resolver, uri) },
                )
                Result.success(metadata.collect(listOf(uri), lookup = ::exportedName).firstOrNull()?.second)
            } catch (error: Exception) {
                Result.failure(error)
            } finally {
                exportInProgress = false
            }
            saved.fold(
                onSuccess = { operation.result.success(mapOf("name" to it)) },
                onFailure = {
                    if (it is ExportCopyException && !it.destinationRemoved) {
                        operation.result.error("export_cleanup", "另存失败，目标目录可能留有未写完的文件，请检查", null)
                    } else {
                        operation.result.error("export_failed", "另存失败，请检查目标目录和存储空间", null)
                    }
                },
            )
        }
    }

    private fun sameDocument(source: Uri, destination: Uri): Boolean =
        source == destination || (source.authority == destination.authority &&
            DocumentsContract.isDocumentUri(activity, source) && DocumentsContract.isDocumentUri(activity, destination) &&
            DocumentsContract.getDocumentId(source) == DocumentsContract.getDocumentId(destination))

    private fun exportedName(uri: Uri): String? =
        resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
            val index = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
            if (index >= 0 && cursor.moveToFirst()) cursor.getString(index)?.takeIf { it.isNotBlank() } else null
        }

    private fun receivedFile(path: String?): ReceivedDocument {
        if (path == null) throw IOException()
        if (path.startsWith("content://")) {
            val item = receiveTree.receivedDocument(Uri.parse(path))
            return ReceivedDocument(item.uri, item.name, item.mime)
        }
        val root = File(activity.filesDir, "received").canonicalFile
        val file = File(path).canonicalFile
        if (file.parentFile != root || !file.isFile) throw IOException()
        val uri = FileProvider.getUriForFile(activity, "${activity.packageName}.received", file)
        return ReceivedDocument(uri, file.name, mimeType(file))
    }

    private fun mimeType(file: File): String =
        MimeTypeMap.getSingleton().getMimeTypeFromExtension(file.extension.lowercase())
            ?: "application/octet-stream"

    fun dispose() {
        importCancellation.cancel()
        picker?.result?.success(null)
        picker = null
        receivedLookup?.let(::cancelReceivedLookup)
        pendingExport?.result?.success(null)
        pendingExport = null
        readers.dispose()
        imports.shutdownNow()
        metadata.dispose()
        exports.shutdown()
    }

    private fun clipUris(intent: Intent): List<Uri> {
        val clip = intent.clipData ?: return emptyList()
        return (0 until clip.itemCount).mapNotNull { clip.getItemAt(it).uri }
    }

    private fun describeImport(
        result: MethodChannel.Result,
        uris: List<Uri>,
        text: String?,
        cancellation: AndroidDocumentMetadata.Cancellation,
    ) {
        imports.execute {
            try {
                val description = if (cancellation.cancelled) null else describe(uris, text, cancellation)
                result.success(description.takeUnless { cancellation.cancelled })
            } catch (_: Exception) {
                if (cancellation.cancelled) {
                    result.success(null)
                } else {
                    result.error("document_io", "无法读取系统文档，请重新选择该文件", null)
                }
            }
        }
    }

    private fun describe(
        uris: List<Uri>,
        text: String?,
        cancellation: AndroidDocumentMetadata.Cancellation,
    ): Map<String, Any?> {
        val distinct = uris.distinct()
        val selected = distinct.take(MAX_FILES)
        val files = metadata.collect(selected, cancellation, lookup = ::describeFile)
            .map { (uri, info) ->
                mapOf("source" to uri.toString(), "name" to info.name, "size" to info.size, "lastModified" to info.lastModified)
            }
        return mapOf(
            "files" to files, "text" to text, "unreadable" to selected.size - files.size,
            "limited" to distinct.size - selected.size,
        )
    }

    private fun describeFile(uri: Uri): DocumentInfo? {
        if (uri.scheme != "content") return null
        var name: String? = null
        var size: Long? = null
        var lastModified: Long? = null
        val withModified = try {
            resolver.query(uri, SOURCE_COLUMNS_WITH_MODIFIED, null, null, null)
        } catch (error: RuntimeException) {
            // Share providers may support only the columns defined by OpenableColumns.
            if (error is SecurityException) throw error
            null
        }
        val info = withModified ?: resolver.query(uri, SOURCE_COLUMNS, null, null, null)
        info?.use { cursor ->
            if (cursor.moveToFirst()) {
                val nameColumn = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (nameColumn >= 0) name = cursor.getString(nameColumn)
                size = cursor.optionalLong(OpenableColumns.SIZE)
                lastModified = cursor.optionalLong(DocumentsContract.Document.COLUMN_LAST_MODIFIED)
            }
        }
        val length = size ?: resolver.openAssetFileDescriptor(uri, "r")?.use { it.length }
        if (name.isNullOrEmpty() || length == null || length < 0) return null
        return DocumentInfo(name!!, length, lastModified?.takeIf { it > 0 })
    }

    private fun readLastModified(uri: Uri): Long? =
        resolver.query(uri, SOURCE_COLUMNS_WITH_MODIFIED, null, null, null)?.use { cursor ->
            if (cursor.moveToFirst()) cursor.optionalLong(DocumentsContract.Document.COLUMN_LAST_MODIFIED) else null
        }

    private fun Cursor.optionalLong(column: String): Long? {
        val index = getColumnIndex(column)
        return if (index >= 0 && !isNull(index)) getLong(index) else null
    }

    private data class PendingPick(
        val result: MethodChannel.Result,
        val cancellation: AndroidDocumentMetadata.Cancellation,
        val folder: Boolean,
    )
    private data class PendingShare(val uris: List<Uri>, val text: String?)
    private data class DocumentInfo(val name: String, val size: Long, val lastModified: Long?)
    private data class ReceivedDocument(val uri: Uri, val name: String, val mime: String)
    private class ReceivedLookup(val id: Long?, val result: MethodChannel.Result) {
        val cancellation = AndroidDocumentMetadata.Cancellation()
    }
    private data class Export(val file: ReceivedDocument, val result: MethodChannel.Result)

    private companion object {
        val SOURCE_COLUMNS = arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)
        val SOURCE_COLUMNS_WITH_MODIFIED = SOURCE_COLUMNS + DocumentsContract.Document.COLUMN_LAST_MODIFIED
        const val PICK_FILES = 17092
        const val SAVE_FILE = 17093
        const val MAX_FILES = 128
    }
}
