package app.jovecomic.app

import android.content.Context
import android.database.Cursor
import android.net.Uri
import android.os.Build
import android.os.CancellationSignal
import android.os.ParcelFileDescriptor
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import android.system.Os
import android.system.OsConstants
import java.io.DataInputStream
import java.io.OutputStream
import java.util.zip.Deflater
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

/** 只接受系统选择器返回的内容 URI。文档 ID 仅交给 DocumentsContract，绝不当作本机路径。 */
internal class ExchangeDocuments(context: Context, private val signal: CancellationSignal) {
    private val store = ExchangeStore(context.noBackupFilesDir)
    private val resolver = context.contentResolver
    private val buffer = ByteArray(64 * 1024)

    fun pick(uri: Uri, kind: String): Map<String, String> {
        val folder = kind == "folder"
        val root = if (folder) {
            checkExchange(DocumentsContract.isTreeUri(uri), "请选择图片目录")
            val treeId = DocumentsContract.getTreeDocumentId(uri)
            ExchangePolicy.checkDocumentId(treeId)
            DocumentsContract.buildDocumentUriUsingTree(uri, treeId)
        } else {
            uri
        }
        val document = query(root) { cursor ->
            checkExchange(cursor.moveToFirst(), "无法获取所选文件信息")
            readDocument(cursor)
        }
        ExchangePolicy.checkName(document.name)
        checkExchange(folder == document.directory, "所选文件和导入类型不匹配")
        val source = if (folder) {
            ExchangePolicy.Document(document.name, "folder", ExchangePolicy.MAX_ARCHIVE)
        } else {
            ExchangePolicy.document(document.name, kind == "migration")
        }
        val id = store.stage { output ->
            when (source.format) {
                "folder" -> archive(output) { writeTree(uri, document.id, it) }
                "pdf" -> store.withTemporaryFile { pdf ->
                    pdf.outputStream().use { copy(root, it, source.byteLimit, document.size) }
                    archive(output) { renderPdf(pdf, it, signal) }
                }
                // ZIP/CBZ/EPUB 原字节移交。中央目录、软链接、路径和解压预算由 Go 在导入前统一校验。
                else -> copy(root, output, source.byteLimit, document.size)
            }
            signal.throwIfCanceled()
        }
        val format = if (folder || source.format == "pdf") "zip" else source.format
        return mapOf("fileId" to id, "title" to source.title, "format" to format)
    }

    fun save(uri: Uri, id: String) {
        val source = store.open(id)
        val size = source.statSize
        DataInputStream(ParcelFileDescriptor.AutoCloseInputStream(source).buffered()).use { input ->
            // 在打开目标前核对 Go 生成的 CBZ，避免把其它种类的交换文件当作漫画写出。
            input.mark(4)
            checkExchange(input.readInt() == 0x504b0304, "待导出文件不是漫画归档")
            input.reset()
            signal.throwIfCanceled()
            val target = resolver.openFileDescriptor(uri, "wt", signal) ?: throw ExchangeFailure("无法写入所选文件")
            ParcelFileDescriptor.AutoCloseOutputStream(target).use { output ->
                copyExchange(input, output, ExchangePolicy.MAX_ARCHIVE, size, buffer, signal::throwIfCanceled)
            }
        }
    }

    private fun copy(uri: Uri, output: OutputStream, limit: Long, size: Long?) {
        signal.throwIfCanceled()
        val source = resolver.openAssetFileDescriptor(uri, "r", signal) ?: throw ExchangeFailure("无法读取所选文件")
        source.use {
            val stat = Os.fstat(source.fileDescriptor)
            checkExchange(!OsConstants.S_ISREG(stat.st_mode) || stat.st_nlink <= 1L, "不支持硬链接文件")
            source.createInputStream().use { input ->
                copyExchange(input, output, limit, size, buffer, signal::throwIfCanceled)
            }
        }
    }

    private fun archive(output: OutputStream, write: (ZipOutputStream) -> Unit) {
        ZipOutputStream(LimitedArchiveOutput(output)).use { zip ->
            // 图片已经压缩，按流写入，避免为了计算 CRC 在内存暂存整页。
            zip.setLevel(Deflater.NO_COMPRESSION)
            write(zip)
        }
    }

    private data class Entry(val id: String, val name: String, val directory: Boolean, val size: Long?)

    private fun <T> query(uri: Uri, read: (Cursor) -> T): T {
        signal.throwIfCanceled()
        val columns = arrayOf(
            Document.COLUMN_DOCUMENT_ID, Document.COLUMN_DISPLAY_NAME, Document.COLUMN_MIME_TYPE,
            Document.COLUMN_SIZE, Document.COLUMN_FLAGS,
        )
        val cursor = resolver.query(uri, columns, null, null, null, signal) ?: throw ExchangeFailure("无法访问所选文档")
        return cursor.use {
            val extras = it.extras
            checkExchange(
                !extras.getBoolean(DocumentsContract.EXTRA_LOADING) && !extras.containsKey(DocumentsContract.EXTRA_ERROR),
                "文件列表未加载完整，请稍后重试",
            )
            read(it)
        }
    }

    private fun readDocument(cursor: Cursor): Entry {
        val name = cursor.getString(cursor.getColumnIndexOrThrow(Document.COLUMN_DISPLAY_NAME)).orEmpty()
        val id = cursor.getString(cursor.getColumnIndexOrThrow(Document.COLUMN_DOCUMENT_ID)).orEmpty()
        val mime = cursor.getString(cursor.getColumnIndexOrThrow(Document.COLUMN_MIME_TYPE)).orEmpty()
        val flags = cursor.getInt(cursor.getColumnIndexOrThrow(Document.COLUMN_FLAGS))
        ExchangePolicy.checkDocumentId(id)
        val partial = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && flags and Document.FLAG_PARTIAL != 0
        checkExchange(
            flags and Document.FLAG_VIRTUAL_DOCUMENT == 0 && !partial && !mime.contains("symlink", ignoreCase = true),
            "不支持虚拟文档、链接或不完整的文件",
        )
        val column = cursor.getColumnIndex(Document.COLUMN_SIZE)
        val size = if (column < 0 || cursor.isNull(column)) null else cursor.getLong(column).takeIf { it >= 0 }
        return Entry(id, name, mime == Document.MIME_TYPE_DIR, size)
    }

    private fun writeTree(tree: Uri, rootId: String, zip: ZipOutputStream) {
        checkExchange(rootId == DocumentsContract.getTreeDocumentId(tree), "所选目录已经变化")
        val seen = hashSetOf(rootId)
        var images = 0
        var metadataBudget = 4 * 1024 * 1024
        fun visit(parentId: String, prefix: String, depth: Int) {
            checkExchange(depth <= ExchangePolicy.MAX_DEPTH, "图片目录层级过深")
            val names = HashSet<String>()
            var pages = 0
            val children = DocumentsContract.buildChildDocumentsUriUsingTree(tree, parentId)
            query(children) { cursor ->
                while (cursor.moveToNext()) {
                    signal.throwIfCanceled()
                    checkExchange(seen.size <= ExchangePolicy.MAX_ENTRIES, "所选目录包含过多文件")
                    val item = readDocument(cursor)
                    val path = ExchangePolicy.childPath(prefix, item.name)
                    metadataBudget -= path.length + item.id.length
                    checkExchange(metadataBudget >= 0, "目录信息超过大小限制")
                    checkExchange(seen.add(item.id) && names.add(item.name), "所选目录存在循环、重复文件或链接")
                    if (item.name.startsWith('.') || item.name == "__MACOSX") continue
                    if (item.directory) {
                        visit(item.id, "$path/", depth + 1)
                    } else if (ExchangePolicy.isImage(item.name)) {
                        checkExchange(++pages <= ExchangePolicy.MAX_CHAPTER_IMAGES, "单章图片超过 4096 张")
                        checkExchange(++images <= ExchangePolicy.MAX_IMAGES, "所选图片数量超出限制")
                        val child = DocumentsContract.buildDocumentUriUsingTree(tree, item.id)
                        zip.putNextEntry(ZipEntry(path))
                        copy(child, zip, ExchangePolicy.MAX_IMAGE, item.size)
                        zip.closeEntry()
                    }
                }
            }
        }
        visit(rootId, "", 0)
        checkExchange(images > 0, "目录中没有可读的漫画图片")
    }
}
