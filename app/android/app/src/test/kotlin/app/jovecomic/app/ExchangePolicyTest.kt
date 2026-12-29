package app.jovecomic.app

import java.io.ByteArrayOutputStream
import java.util.concurrent.CancellationException
import java.util.zip.ZipEntry
import java.util.zip.ZipInputStream
import java.util.zip.ZipOutputStream

/** 离线 JVM 回归，可将本文件与 ExchangePolicy.kt 一起用 kotlinc 编译后运行 main。 */
fun main() {
    val tests = listOf(
        ::handlesAndPaths, ::documentFormats, ::exportNames, ::migrationBytes, ::truncatedAndOversized,
        ::interruptedCopy, ::nestedArchive, ::archiveBudget, ::pdfBitmapBudget,
    )
    for (test in tests) {
        test()
        println("PASS ${test.name}")
    }
}

private fun rejects(block: () -> Unit) {
    try {
        block()
        error("应拒绝无效输入")
    } catch (_: ExchangeFailure) {
        // 仅接受预期的可向用户展示的错误。
    }
}

private fun handlesAndPaths() = with(ExchangePolicy) {
    val id = "0123456789abcdef".repeat(2)
    check(isId(id))
    for (bad in listOf("", "../$id", id.uppercase(), id.drop(1), "$id.cbz", "$id\n")) check(!isId(bad))
    for (bad in listOf("", ".", "..", ".. ", "../p.jpg", "p\\q", "C:a", "a\u0000b", "file\n")) {
        rejects { childPath("卷/", bad) }
    }
    checkDocumentId("primary:Books/短篇集/1.jpg")
    rejects { checkDocumentId("primary:Books/../别的目录") }
    rejects { checkDocumentId("root:..\\other") }
    rejects { childPath("卷/".repeat(255), "1.jpg") }
}

private fun documentFormats() = with(ExchangePolicy) {
    for (ext in listOf("zip", "cbz", "epub", "pdf")) {
        val item = document("海.风.${ext.uppercase()}", migration = false)
        check(item.title == "海.风" && item.format == ext)
        check(item.byteLimit == if (ext == "pdf") MAX_PDF else MAX_ARCHIVE)
    }
    for (ext in listOf("tachibk", "PROTO.GZ", "json")) {
        val item = document("收藏.v2.$ext", migration = true)
        check(item.title == "收藏.v2" && item.format == "migration" && item.byteLimit == 16L shl 20)
    }
    rejects { document("file.zip", migration = true) }
    rejects { document("file.json", migration = false) }
    rejects { document("backup.gz", migration = true) }
    rejects { document("foo.tachibk.apk", migration = true) }
    rejects { document("../file.zip", migration = false) }
    check(isImage("第一张.JPEG") && isImage("2.webp") && !isImage("1.jpg.exe"))
}

private fun exportNames() = with(ExchangePolicy) {
    check(exportName("第1话.CBZ") == "第1话.cbz")
    check(exportName("../\\...") == "JoveComic.cbz")
    check(exportName("a/b\\c\u0000d") == "a_b_c_d.cbz")
    check(exportName("a".repeat(79) + "📖") == "a".repeat(79) + ".cbz")
}

private fun migrationBytes() {
    val input = ByteArray(130_010) { it.toByte() }
    val output = ByteArrayOutputStream()
    copyExchange(input.inputStream(), output, input.size.toLong(), null, ByteArray(513)) {}
    check(output.toByteArray().contentEquals(input))
}

private fun truncatedAndOversized() {
    val input = byteArrayOf(1, 2, 3)
    val output = ByteArrayOutputStream()
    rejects { copyExchange(input.inputStream(), output, 3, 4, ByteArray(2)) {} }
    check(output.size() == 0)
    rejects { copyExchange(input.inputStream(), output, 2, null, ByteArray(2)) {} }
    check(output.size() == 2)
    rejects { copyExchange(input.inputStream(), output, 10, 4, ByteArray(2)) {} }
    rejects { copyExchange(byteArrayOf().inputStream(), output, 10, null, ByteArray(2)) {} }
}

private fun interruptedCopy() {
    val output = ByteArrayOutputStream()
    try {
        copyExchange(ByteArray(12).inputStream(), output, 12, 12, ByteArray(4)) {
            if (output.size() == 4) throw CancellationException()
        }
        error("取消后不应继续复制")
    } catch (_: CancellationException) {
        check(output.size() == 4)
    }
}

private fun nestedArchive() {
    val output = ByteArrayOutputStream()
    val entries = listOf("第1话/01.png", "第2话/01.png")
    ZipOutputStream(LimitedArchiveOutput(output)).use { zip ->
        for ((i, path) in entries.withIndex()) {
            zip.putNextEntry(ZipEntry(ExchangePolicy.childPath(path.substringBefore('/') + "/", "01.png")))
            copyExchange(byteArrayOf(i.toByte()).inputStream(), zip, 1, 1, ByteArray(4)) {}
            zip.closeEntry()
        }
    }
    ZipInputStream(output.toByteArray().inputStream()).use { zip ->
        for ((i, path) in entries.withIndex()) {
            check(zip.nextEntry.name == path && zip.read() == i && zip.read() == -1)
        }
        check(zip.nextEntry == null)
    }
}

private fun archiveBudget() {
    val output = ByteArrayOutputStream()
    val limited = LimitedArchiveOutput(output, 4)
    limited.write(1)
    limited.write(byteArrayOf(2, 3, 4))
    rejects { limited.write(5) }
    rejects { limited.write(byteArrayOf(5, 6)) }
    check(output.size() == 4)
    rejects { ZipOutputStream(LimitedArchiveOutput(ByteArrayOutputStream(), 8)).close() }
}

private fun pdfBitmapBudget() = with(ExchangePolicy) {
    check(pdfSize(500, 700) == (1500 to 2100))
    for ((w, h) in listOf(4096 to 2000, 2000 to 4096, Int.MAX_VALUE to Int.MAX_VALUE, 100 to 2000)) {
        val (x, y) = pdfSize(w, h)
        check(x in 1..4096 && y in 1..4096 && x.toLong() * y <= 4_000_000)
    }
    rejects { pdfSize(0, 8) }
    rejects { pdfSize(1, Int.MAX_VALUE) }
}
