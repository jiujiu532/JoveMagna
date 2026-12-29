package app.jovecomic.app

import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.pdf.PdfRenderer
import android.os.CancellationSignal
import android.os.ParcelFileDescriptor
import java.io.File
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

/** 每次仅持有一个页面和一张位图，白底保留整页布局，不裁剪或提取 PDF 中的对象。 */
internal fun renderPdf(file: File, archive: ZipOutputStream, signal: CancellationSignal) {
    signal.throwIfCanceled()
    ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY).use { descriptor ->
        val renderer = try {
            PdfRenderer(descriptor)
        } catch (_: SecurityException) {
            throw ExchangeFailure("无法读取加密或受保护的 PDF")
        }
        renderer.use { pdf ->
            checkExchange(pdf.pageCount in 1..ExchangePolicy.MAX_PDF_PAGES, "PDF 为空或超过 512 页")
            for (index in 0 until pdf.pageCount) {
                signal.throwIfCanceled()
                pdf.openPage(index).use { page ->
                    val (width, height) = ExchangePolicy.pdfSize(page.width, page.height)
                    val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
                    try {
                        bitmap.eraseColor(Color.WHITE)
                        page.render(bitmap, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                        signal.throwIfCanceled()
                        archive.putNextEntry(ZipEntry("${(index + 1).toString().padStart(4, '0')}.jpg"))
                        checkExchange(bitmap.compress(Bitmap.CompressFormat.JPEG, 95, archive), "PDF 页面转换失败")
                        archive.closeEntry()
                    } finally {
                        bitmap.recycle()
                    }
                }
            }
        }
    }
}
