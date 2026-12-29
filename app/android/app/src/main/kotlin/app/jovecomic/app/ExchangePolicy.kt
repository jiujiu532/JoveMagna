package app.jovecomic.app

import java.io.FilterOutputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.util.Locale
import kotlin.math.sqrt

// 仅将这里定义的提示交给 Dart，避免透出文档 URI、私有路径和提供方异常。
internal class ExchangeFailure(message: String) : IOException(message)

internal fun checkExchange(valid: Boolean, message: String) {
    if (!valid) throw ExchangeFailure(message)
}

internal object ExchangePolicy {
    // 与 mobilecore 的 comicMaxArchive / comicMaxPage / maxBackupPayloadBytes 对齐。
    const val MAX_ARCHIVE = 1L shl 30
    const val MAX_IMAGE = 32L shl 20
    const val MAX_MIGRATION = 16L shl 20
    const val MAX_PDF = 256L shl 20
    const val MAX_PDF_PAGES = 512
    const val MAX_ENTRIES = 16_384
    const val MAX_IMAGES = 8_192
    const val MAX_CHAPTER_IMAGES = 4_096
    const val MAX_DEPTH = 8
    private val idPattern = Regex("[0-9a-f]{32}")
    private val imageExtensions = setOf("jpg", "jpeg", "png", "webp", "gif")

    fun isId(value: String): Boolean = idPattern.matches(value)

    fun checkName(name: String) {
        checkExchange(
            name.length in 1..255 && name.isNotBlank() && name.trim() !in listOf(".", "..") &&
                name.none { it == '/' || it == '\\' || it == ':' || it.isISOControl() },
            "文件或目录名称不安全",
        )
    }

    fun childPath(prefix: String, name: String): String {
        checkName(name)
        val path = prefix + name
        checkExchange(path.toByteArray(Charsets.UTF_8).size <= 1024, "漫画目录路径过长")
        return path
    }

    fun checkDocumentId(id: String) {
        checkExchange(
            id.length in 1..1024 && id.none { it.isISOControl() } &&
                id.split('/', '\\', ':').none { it == ".." || it == "." },
            "文档标识无效",
        )
    }

    fun isImage(name: String): Boolean = name.substringAfterLast('.', "").lowercase(Locale.ROOT) in imageExtensions

    data class Document(val title: String, val format: String, val byteLimit: Long)

    fun document(name: String, migration: Boolean): Document {
        checkName(name)
        val lower = name.lowercase(Locale.ROOT)
        val ext = if (lower.endsWith(".proto.gz")) "proto.gz" else lower.substringAfterLast('.', "")
        val title = name.dropLast(ext.length + 1).trim()
        if (migration) {
            checkExchange(ext in listOf("tachibk", "proto.gz", "json"), "请选择 .tachibk、.proto.gz 或 .json 备份")
            return Document(title.ifBlank { "备份" }, "migration", MAX_MIGRATION)
        }
        checkExchange(ext in listOf("zip", "cbz", "epub", "pdf"), "请选择 ZIP、CBZ、图片型 EPUB 或 PDF")
        return Document(title.ifBlank { "本地漫画" }, ext, if (ext == "pdf") MAX_PDF else MAX_ARCHIVE)
    }

    // 此名称仅作系统保存对话框的建议值，不参与本机路径拼接。
    fun exportName(suggestion: String): String {
        val name = suggestion.trim()
        val stem = if (name.endsWith(".cbz", ignoreCase = true)) name.dropLast(4) else name
        val safe = buildString {
            for (c in stem.take(80)) {
                append(if (c.isISOControl() || c in "\\/:*?\"<>|") '_' else c)
            }
        }.trim(' ', '.', '_').trimEnd { it.isHighSurrogate() }
        return "${safe.ifBlank { "JoveComic" }}.cbz"
    }

    // 最大单张 ARGB_8888 位图约 16 MiB，先用 Double 运算，避免畸形页面宽高相乘溢出。
    fun pdfSize(width: Int, height: Int): Pair<Int, Int> {
        checkExchange(width > 0 && height > 0, "PDF 页面尺寸无效")
        val scale = minOf(3.0, 4096.0 / maxOf(width, height), sqrt(4_000_000.0 / width / height))
        val w = (width * scale).toInt()
        val h = (height * scale).toInt()
        checkExchange(w > 0 && h > 0, "PDF 页面比例超出处理范围")
        return w to h
    }
}

// 提供方可以不报大小，逐块核验实际长度，同时识别已知长度的截断输入。
internal fun copyExchange(
    input: InputStream,
    output: OutputStream,
    limit: Long,
    expected: Long?,
    buffer: ByteArray,
    checkCancelled: () -> Unit,
) {
    checkExchange(expected == null || expected <= limit, "所选文件超过大小限制")
    var total = 0L
    while (true) {
        checkCancelled()
        val count = input.read(buffer)
        if (count < 0) break
        checkExchange(count > 0, "无法继续读取文件")
        total += count
        checkExchange(total <= limit, "所选文件超过大小限制")
        output.write(buffer, 0, count)
    }
    checkExchange(total > 0 && (expected == null || total == expected), "文件为空或未读取完整")
}

// 同时计入 ZIP 文件头、数据描述符和中央目录，超限的半成品不会交给核心。
internal class LimitedArchiveOutput(output: OutputStream, private var remaining: Long = ExchangePolicy.MAX_ARCHIVE) :
    FilterOutputStream(output) {
    override fun write(value: Int) {
        checkExchange(remaining >= 1, "生成的漫画归档超过大小限制")
        remaining--
        out.write(value)
    }

    override fun write(data: ByteArray, offset: Int, length: Int) {
        checkExchange(length <= remaining, "生成的漫画归档超过大小限制")
        remaining -= length
        out.write(data, offset, length)
    }
}
