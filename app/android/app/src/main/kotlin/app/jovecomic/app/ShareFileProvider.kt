package app.jovecomic.app

import android.content.ContentProvider
import android.content.ContentValues
import android.database.Cursor
import android.database.MatrixCursor
import android.net.Uri
import android.os.ParcelFileDescriptor
import android.provider.OpenableColumns
import java.io.File
import java.io.FileNotFoundException
import java.util.Locale

/**
 * 轻量纯原生临时图片分享 ContentProvider（零额外 AndroidX 依赖、零外部存储权限）。
 * 仅只读映射 `cacheDir/shared_images/` 下的单层扁平安全文件名。
 */
class ShareFileProvider : ContentProvider() {
    companion object {
        const val SHARED_DIR_NAME = "shared_images"
        private val DEFAULT_PROJECTION = arrayOf(
            OpenableColumns.DISPLAY_NAME,
            OpenableColumns.SIZE,
        )
    }

    override fun onCreate(): Boolean = true

    override fun getType(uri: Uri): String {
        val file = resolveSafeSharedFile(uri)
        return mimeTypeForName(file.name)
    }

    override fun query(
        uri: Uri,
        projection: Array<out String>?,
        selection: String?,
        selectionArgs: Array<out String>?,
        sortOrder: String?,
    ): Cursor {
        val file = resolveSafeSharedFile(uri)
        val requested = projection ?: DEFAULT_PROJECTION
        val columns = Array(requested.size) { index -> requested[index] }
        val cursor = MatrixCursor(columns, 1)
        if (!file.exists() || !file.isFile) {
            return cursor
        }
        val row = arrayOfNulls<Any>(columns.size)
        for (i in columns.indices) {
            when (columns[i]) {
                OpenableColumns.DISPLAY_NAME -> row[i] = file.name
                OpenableColumns.SIZE -> row[i] = file.length()
                "mime_type" -> row[i] = mimeTypeForName(file.name)
                else -> row[i] = null
            }
        }
        cursor.addRow(row)
        return cursor
    }

    override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor {
        if (mode != "r") {
            throw SecurityException("ShareFileProvider 仅允许只读访问")
        }
        val file = resolveSafeSharedFile(uri)
        if (!file.exists() || !file.isFile) {
            throw FileNotFoundException("共享图片不存在或已过期: ${file.name}")
        }
        return ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)
    }

    override fun insert(uri: Uri, values: ContentValues?): Uri? {
        throw UnsupportedOperationException("ShareFileProvider 为只读提供者")
    }

    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int {
        throw UnsupportedOperationException("ShareFileProvider 为只读提供者")
    }

    override fun update(
        uri: Uri,
        values: ContentValues?,
        selection: String?,
        selectionArgs: Array<out String>?,
    ): Int {
        throw UnsupportedOperationException("ShareFileProvider 为只读提供者")
    }

    private fun resolveSafeSharedFile(uri: Uri): File {
        val ctx = context ?: throw IllegalStateException("ContentProvider 尚未就绪")
        val expectedAuthority = "${ctx.packageName}.shareprovider"
        if (uri.authority != expectedAuthority) {
            throw SecurityException("非法共享 Authority")
        }
        val rawEncodedPath = uri.encodedPath.orEmpty()
        if (rawEncodedPath.isEmpty() || rawEncodedPath.contains("..") || rawEncodedPath.indexOf('/', 1) != -1) {
            throw SecurityException("拒绝嵌套或越界的共享路径")
        }
        val segments = uri.pathSegments
        if (segments == null || segments.size != 1) {
            throw SecurityException("仅允许单层扁平共享文件名")
        }
        val fileName = segments[0]
        if (
            fileName.isBlank() ||
            fileName.startsWith(".") ||
            fileName.contains("..") ||
            fileName.contains('/') ||
            fileName.contains('\\') ||
            fileName.contains('\u0000')
        ) {
            throw SecurityException("拒绝不安全的共享文件名")
        }
        val sharedDir = File(ctx.cacheDir, SHARED_DIR_NAME).canonicalFile
        val targetFile = File(sharedDir, fileName).canonicalFile
        if (targetFile.parentFile != sharedDir) {
            throw SecurityException("共享文件路径越界")
        }
        return targetFile
    }

    private fun mimeTypeForName(name: String): String {
        val lower = name.lowercase(Locale.ROOT)
        return when {
            lower.endsWith(".png") -> "image/png"
            lower.endsWith(".jpg") || lower.endsWith(".jpeg") -> "image/jpeg"
            lower.endsWith(".webp") -> "image/webp"
            lower.endsWith(".gif") -> "image/gif"
            else -> "application/octet-stream"
        }
    }
}
