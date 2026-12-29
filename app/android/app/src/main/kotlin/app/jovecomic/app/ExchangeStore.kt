package app.jovecomic.app

import android.os.ParcelFileDescriptor
import android.os.Process
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import android.system.StructStat
import java.io.File
import java.io.OutputStream
import java.util.UUID

/** 与 NativeBridge.resolvePrivateDirectory 和 Go 的 comicExchange 共用目录。仅从 I/O 线程调用。 */
internal class ExchangeStore(private val privateDirectory: File) {
    private fun stat(file: File): StructStat? = try {
        Os.lstat(file.path)
    } catch (e: ErrnoException) {
        if (e.errno != OsConstants.ENOENT) throw e
        null
    }

    private fun directory(create: Boolean): File? {
        var dir = privateDirectory
        for (part in listOf("jovecomic_v2", "exchange")) {
            dir = File(dir, part)
            if (stat(dir) == null) {
                if (!create) return null
                dir.mkdir() // 核心可能同时建目录，以 lstat 复核结果为准。
            }
            val info = Os.lstat(dir.path)
            checkExchange(OsConstants.S_ISDIR(info.st_mode) && info.st_uid == Process.myUid(), "交换目录不可用")
        }
        return dir
    }

    private fun checkRegular(info: StructStat) {
        checkExchange(
            OsConstants.S_ISREG(info.st_mode) && info.st_nlink == 1L && info.st_uid == Process.myUid(),
            "交换文件无效或包含链接",
        )
    }

    private fun resolve(id: String): File? {
        checkExchange(ExchangePolicy.isId(id), "交换文件标识无效")
        return directory(create = false)?.let { File(it, id) }
    }

    fun discard(id: String) {
        val file = resolve(id) ?: return
        checkRegular(stat(file) ?: return)
        Os.remove(file.path)
    }

    fun open(id: String): ParcelFileDescriptor {
        val file = resolve(id) ?: throw ExchangeFailure("交换文件已失效")
        val before = stat(file) ?: throw ExchangeFailure("交换文件已失效")
        checkRegular(before)
        val fd = Os.open(file.path, OsConstants.O_RDONLY or OsConstants.O_NOFOLLOW or OsConstants.O_NONBLOCK, 0)
        try {
            val actual = Os.fstat(fd)
            checkRegular(actual)
            checkExchange(
                before.st_dev == actual.st_dev && before.st_ino == actual.st_ino &&
                    actual.st_size in 1..ExchangePolicy.MAX_ARCHIVE,
                "交换文件已变化或超过大小限制",
            )
            return ParcelFileDescriptor.dup(fd)
        } finally {
            Os.close(fd)
        }
    }

    // 使用私有临时文件接收流，完整写完才发布随机标识。PDF 原件单独暂存以提供可定位的描述符。
    fun <T> withTemporaryFile(action: (File) -> T): T {
        val file = File.createTempFile(".jove-", ".part", directory(create = true)!!)
        try {
            return action(file)
        } finally {
            if (stat(file) != null) Os.remove(file.path)
        }
    }

    fun stage(write: (OutputStream) -> Unit): String = withTemporaryFile { temp ->
        temp.outputStream().buffered(64 * 1024).use(write)
        val id = UUID.randomUUID().toString().replace("-", "")
        val target = File(temp.parentFile, id)
        checkExchange(stat(target) == null && temp.renameTo(target), "无法保存交换文件")
        id
    }
}
