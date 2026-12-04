package io.zeroinnerchat.zero_inner_chat

import android.content.ContentResolver
import android.net.Uri
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import java.io.File
import java.io.IOException
import java.util.UUID
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

internal class AndroidFolderArchive(
    private val resolver: ContentResolver,
    private val work: File,
    private val cancelled: () -> Boolean,
) {
    private var count = 0
    private var bytes = 0L
    private val directories = mutableSetOf<String>()

    fun build(tree: Uri): Map<String, String> {
        val id = DocumentsContract.getTreeDocumentId(tree)
        val root = DocumentsContract.buildDocumentUriUsingTree(tree, id)
        val name = resolver.query(root, arrayOf(Document.COLUMN_DISPLAY_NAME), null, null, null)
            ?.use { cursor -> if (cursor.moveToFirst()) cursor.getString(0) else null }
            ?.let(::component) ?: throw IOException("无法读取所选文件夹")
        if ((name + ".zip").toByteArray(Charsets.UTF_8).size > 220) {
            throw IOException("文件夹名称过长")
        }
        if (!work.isDirectory && !work.mkdirs()) throw IOException("无法创建打包位置")
        val key = UUID.randomUUID().toString().replace("-", "")
        val temporary = File(work, "$key.part")
        val target = File(work, "$key.zip")
        if (!temporary.createNewFile()) throw IOException("无法创建临时压缩包")
        try {
            ZipOutputStream(temporary.outputStream().buffered()).use { zip ->
                zip.setLevel(1)
                addDirectory(zip, tree, id, "$name/", 1)
            }
            checkActive()
            if (temporary.length() > MAX_BYTES || target.exists() || !temporary.renameTo(target)) {
                throw IOException("无法保存打包文件，或压缩包超过 64 GiB")
            }
            return mapOf("path" to target.absolutePath, "name" to "$name.zip")
        } finally {
            temporary.delete()
        }
    }

    private fun addDirectory(zip: ZipOutputStream, tree: Uri, id: String, path: String, depth: Int) {
        addEntry()
        if (depth > 64 || !directories.add(id)) throw IOException("文件夹层级过深或包含循环目录")
        zip.putNextEntry(ZipEntry(path))
        zip.closeEntry()
        val children = DocumentsContract.buildChildDocumentsUriUsingTree(tree, id)
        val entries = resolver.query(children, COLUMNS, null, null, null)?.use { cursor ->
            buildList<Child> {
                while (cursor.moveToNext()) {
                    checkActive()
                    if (size + count >= MAX_ENTRIES) throw IOException("文件夹条目超过 10,000 项")
                    add(Child(cursor.getString(0), component(cursor.getString(1)), cursor.getString(2)))
                }
            }
        } ?: throw IOException("无法读取子目录")
        val uniqueNames = mutableSetOf<String>()
        for (child in entries) {
            if (!uniqueNames.add(child.name.lowercase())) throw IOException("文件夹内存在无法区分的同名项目")
            val entry = path + child.name
            if (child.mime == Document.MIME_TYPE_DIR) {
                addDirectory(zip, tree, child.id, "$entry/", depth + 1)
            } else {
                addFile(zip, DocumentsContract.buildDocumentUriUsingTree(tree, child.id), entry)
            }
        }
    }

    private fun addFile(zip: ZipOutputStream, uri: Uri, name: String) {
        addEntry()
        zip.putNextEntry(ZipEntry(name))
        val input = resolver.openInputStream(uri) ?: throw IOException("无法读取所选文件")
        input.use { source ->
            val buffer = ByteArray(64 * 1024)
            while (true) {
                checkActive()
                val length = source.read(buffer)
                if (length < 0) break
                bytes += length
                if (bytes > MAX_BYTES) throw IOException("文件夹超过 64 GiB")
                zip.write(buffer, 0, length)
            }
        }
        zip.closeEntry()
    }

    private fun addEntry() {
        checkActive()
        if (++count > MAX_ENTRIES) throw IOException("文件夹条目超过 10,000 项")
    }

    private fun checkActive() {
        if (cancelled()) throw IOException("已取消打包")
    }

    private fun component(name: String?): String {
        if (name.isNullOrEmpty() || name.endsWith('.') || name.endsWith(' ') ||
            name.toByteArray(Charsets.UTF_8).size > 240 || BAD_NAME.containsMatchIn(name) ||
            RESERVED.matches(name.substringBefore('.').trimEnd())) {
            throw IOException("文件夹包含不受支持的名称")
        }
        return name
    }

    private data class Child(val id: String, val name: String, val mime: String)

    private companion object {
        const val MAX_BYTES = 64L * 1024 * 1024 * 1024
        const val MAX_ENTRIES = 10_000
        val COLUMNS = arrayOf(Document.COLUMN_DOCUMENT_ID, Document.COLUMN_DISPLAY_NAME, Document.COLUMN_MIME_TYPE)
        val BAD_NAME = Regex("[<>:\"/\\\\|?*\\x00-\\x1f\\x7f\\u061c\\u200e\\u200f\\u202a-\\u202e\\u2066-\\u2069]")
        val RESERVED = Regex("CON|PRN|AUX|NUL|CONIN\\$|CONOUT\\$|COM[0-9¹²³]|LPT[0-9¹²³]", RegexOption.IGNORE_CASE)
    }
}
