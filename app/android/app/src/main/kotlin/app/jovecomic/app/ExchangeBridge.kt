package app.jovecomic.app

import android.app.Activity
import android.content.ContentResolver
import android.content.Intent
import android.os.CancellationSignal
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executor

/** 选择器和回执归主线程，文件操作与取消后的清理由 MainActivity 的单线程队列串行完成。 */
internal class ExchangeBridge(private val activity: Activity, private val io: Executor) {
    companion object {
        const val REQUEST_PICK = 4110
        const val REQUEST_SAVE = 4111
    }

    private class Request(
        val code: Int,
        val result: MethodChannel.Result,
        val kind: String,
        val id: String,
    ) {
        val signal = CancellationSignal()
        var processing = false
        var stagedId: String? = null // 仅 I/O 线程访问
        fun cancelled() = result.success(if (code == REQUEST_SAVE) false else null)
    }

    private var pending: Request? = null
    val selecting: Boolean get() = pending?.processing == false

    fun handle(call: MethodCall, result: MethodChannel.Result, pickerBusy: Boolean) {
        val args = call.arguments as? Map<*, *>
        val id = args?.get("fileId") as? String ?: ""
        val kind = args?.get("kind") as? String ?: ""
        val pick = call.method == "pickExchangeFile"
        if (pick && kind !in listOf("comic", "folder", "migration") || !pick && !ExchangePolicy.isId(id)) {
            result.error("INVALID_PAYLOAD", "导入类型或交换文件标识无效", null)
            return
        }
        if (call.method == "discardExchangeFile") {
            if (pending?.id == id) {
                result.error("BUSY", "文件仍在导出中", null)
                return
            }
            val context = activity.applicationContext
            io.execute {
                try {
                    ExchangeStore(context.noBackupFilesDir).discard(id)
                    result.success(null)
                } catch (_: Exception) {
                    result.error("DISCARD_FAILED", "无法清理交换文件", null)
                }
            }
            return
        }
        if (pickerBusy || pending != null) {
            result.error("BUSY", "已有正在进行的文件操作或身份验证", null)
            return
        }
        val intent = when {
            !pick -> Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = "application/vnd.comicbook+zip"
                putExtra(Intent.EXTRA_TITLE, ExchangePolicy.exportName(args?.get("fileName") as? String ?: ""))
            }
            kind == "folder" -> Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
            else -> Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                // CBZ、TACHIBK 等没有跨提供方统一的 MIME 类型，返回后按显示名和实际字节核验。
                type = "*/*"
            }
        }
        val code = if (pick) REQUEST_PICK else REQUEST_SAVE
        pending = Request(code, result, kind, id)
        try {
            @Suppress("DEPRECATION")
            activity.startActivityForResult(intent, code)
        } catch (_: RuntimeException) {
            pending = null
            result.error("PICKER_UNAVAILABLE", "系统未提供文件选择器", null)
        }
    }

    fun onResult(code: Int, resultCode: Int, data: Intent?) {
        val request = pending?.takeIf { it.code == code && !it.processing } ?: return
        if (resultCode != Activity.RESULT_OK) {
            pending = null
            request.cancelled()
            return
        }
        val uri = data?.data
        if (uri == null || uri.scheme != ContentResolver.SCHEME_CONTENT || uri.authority.isNullOrBlank()) {
            pending = null
            request.result.error("INVALID_DOCUMENT", "请选择系统提供的文档或目录", null)
            return
        }
        request.processing = true
        val context = activity.applicationContext
        io.execute {
            var response: Any? = null
            val error = try {
                request.signal.throwIfCanceled()
                val documents = ExchangeDocuments(context, request.signal)
                if (request.code == REQUEST_SAVE) {
                    documents.save(uri, request.id)
                    response = true
                } else {
                    val info = documents.pick(uri, request.kind)
                    request.stagedId = info.getValue("fileId")
                    response = info
                }
                null
            } catch (e: ExchangeFailure) {
                e.message
            } catch (_: OutOfMemoryError) {
                "可用内存不足，请选择较小的文件"
            } catch (_: Exception) {
                "无法读写文件，请检查文件内容、访问权限和剩余空间"
            }
            activity.runOnUiThread {
                if (pending !== request) return@runOnUiThread
                pending = null
                if (error == null) {
                    request.result.success(response)
                } else {
                    val errorCode = if (code == REQUEST_SAVE) "EXPORT_FAILED" else "IMPORT_FAILED"
                    request.result.error(errorCode, error, null)
                }
            }
        }
    }

    fun dispose() {
        val request = pending ?: return
        pending = null
        request.signal.cancel()
        request.cancelled()
        if (request.processing && request.code == REQUEST_PICK) {
            // 即使写完与 Activity 销毁同时发生，也要清掉尚未交给 Dart 的输入。
            val context = activity.applicationContext
            io.execute {
                request.stagedId?.let { id -> runCatching { ExchangeStore(context.noBackupFilesDir).discard(id) } }
            }
        }
    }
}
