package app.jovecomic.app

import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ClipData
import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.Uri
import android.os.Build
import android.os.SystemClock
import android.view.KeyEvent
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileOutputStream
import java.util.Locale
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    companion object {
        private const val CHANNEL = "app.jovecomic.app/storage"
        private const val REQ_EXPORT_BACKUP = 4101
        private const val REQ_IMPORT_BACKUP = 4102
        private const val REQ_SAVE_IMAGE = 4103
        private const val MAX_BACKUP_BYTES = 16 * 1024 * 1024 // 16 MiB
        private const val MAX_IMAGE_BYTES = 32 * 1024 * 1024 // 32 MiB
        private const val SHARE_CACHE_TTL_MS = 60 * 60 * 1000L // 1 小时
        private const val VOLUME_REPEAT_THROTTLE_MS = 180L
        private const val NOTIFICATION_CHANNEL_ID = "jove_downloads"
        private const val NOTIFICATION_CHANNEL_NAME = "下载与追更进度"
    }

    private val ioPool = Executors.newSingleThreadExecutor()
    private val exchange = ExchangeBridge(this, ioPool)
    private val privacy = DevicePrivacy(this)
    private var storageChannel: MethodChannel? = null
    private var interceptVolumeKeys = false
    private var lastVolumeDispatchAtMs = 0L

    private var pendingExportResult: MethodChannel.Result? = null
    private var pendingExportBytes: ByteArray? = null
    private var pendingImportResult: MethodChannel.Result? = null
    private var pendingSaveImageResult: MethodChannel.Result? = null
    private var pendingSaveImageBytes: ByteArray? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // 提供 JoveComic 正式端独立私有目录、SAF 字节交接、阅读屏幕/按键与分享通知桥接，零外部存储权限。
        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
        storageChannel = channel
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "privateDirectory" -> result.success(noBackupFilesDir.absolutePath)
                "pickExchangeFile", "saveExchangeFile", "discardExchangeFile" ->
                    exchange.handle(call, result, hasPendingDocumentPicker())
                "setPrivacyScreen" -> privacy.setScreen((call.arguments as? Map<*, *>)?.get("enabled") as? Boolean, result)
                "authenticateDevice" -> {
                    if (hasPendingDocumentPicker()) result.success(false) else privacy.authenticate(result)
                }
                "setKeepScreenOn" -> {
                    val enabled = call.argument<Boolean>("enabled") ?: false
                    runOnUiThread {
                        if (!isFinishing && !isDestroyed) {
                            if (enabled) {
                                window?.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                            } else {
                                window?.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                            }
                        }
                        result.success(null)
                    }
                }
                "setVolumeKeyIntercept" -> {
                    val enabled = call.argument<Boolean>("enabled") ?: false
                    interceptVolumeKeys = enabled
                    if (!enabled) {
                        lastVolumeDispatchAtMs = 0L
                    }
                    result.success(null)
                }
                "exportBackupDocument" -> {
                    if (hasPendingDocumentPicker()) {
                        result.error("BUSY", "已有正在进行的文件选择操作", null)
                        return@setMethodCallHandler
                    }
                    val fileName = call.argument<String>("fileName") ?: "jovecomic-backup.json"
                    val bytes = call.argument<ByteArray>("bytes")
                    if (bytes == null || bytes.isEmpty() || bytes.size > MAX_BACKUP_BYTES) {
                        result.error("INVALID_PAYLOAD", "备份数据为空或超过 16 MiB 限制", null)
                        return@setMethodCallHandler
                    }
                    pendingExportResult = result
                    pendingExportBytes = bytes
                    val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                        addCategory(Intent.CATEGORY_OPENABLE)
                        type = "application/json"
                        putExtra(Intent.EXTRA_TITLE, fileName)
                    }
                    try {
                        @Suppress("DEPRECATION")
                        startActivityForResult(intent, REQ_EXPORT_BACKUP)
                    } catch (e: Exception) {
                        pendingExportResult = null
                        pendingExportBytes = null
                        result.error("PICKER_UNAVAILABLE", e.message ?: "系统未提供文件选择器", null)
                    }
                }
                "importBackupDocument" -> {
                    if (hasPendingDocumentPicker()) {
                        result.error("BUSY", "已有正在进行的文件选择操作", null)
                        return@setMethodCallHandler
                    }
                    pendingImportResult = result
                    val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                        addCategory(Intent.CATEGORY_OPENABLE)
                        type = "*/*"
                        putExtra(
                            Intent.EXTRA_MIME_TYPES,
                            arrayOf("application/json", "text/plain", "application/octet-stream"),
                        )
                    }
                    try {
                        @Suppress("DEPRECATION")
                        startActivityForResult(intent, REQ_IMPORT_BACKUP)
                    } catch (e: Exception) {
                        pendingImportResult = null
                        result.error("PICKER_UNAVAILABLE", e.message ?: "系统未提供文件选择器", null)
                    }
                }
                "saveImageDocument" -> {
                    if (hasPendingDocumentPicker()) {
                        result.error("BUSY", "已有正在进行的文件选择操作", null)
                        return@setMethodCallHandler
                    }
                    val rawName = call.argument<String>("fileName")?.trim().orEmpty()
                    val rawMime = call.argument<String>("mimeType")?.trim().orEmpty()
                    val bytes = call.argument<ByteArray>("bytes")
                    if (bytes == null || bytes.isEmpty() || bytes.size > MAX_IMAGE_BYTES) {
                        result.error("INVALID_PAYLOAD", "图片数据为空或超过 32 MiB 限制", null)
                        return@setMethodCallHandler
                    }
                    val (resolvedMime, defaultExt) = resolveImageMimeAndExt(rawName, rawMime)
                    val mimeType = if (rawMime.isNotEmpty()) rawMime else resolvedMime
                    val fileName = if (rawName.isNotEmpty()) rawName else "jovecomic_page$defaultExt"
                    pendingSaveImageResult = result
                    pendingSaveImageBytes = bytes
                    val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                        addCategory(Intent.CATEGORY_OPENABLE)
                        type = mimeType
                        putExtra(Intent.EXTRA_TITLE, fileName)
                    }
                    try {
                        @Suppress("DEPRECATION")
                        startActivityForResult(intent, REQ_SAVE_IMAGE)
                    } catch (e: Exception) {
                        pendingSaveImageResult = null
                        pendingSaveImageBytes = null
                        result.error("PICKER_UNAVAILABLE", e.message ?: "系统未提供文件选择器", null)
                    }
                }
                "shareImageBytes" -> {
                    val rawName = call.argument<String>("fileName")?.trim().orEmpty()
                    val rawMime = call.argument<String>("mimeType")?.trim().orEmpty()
                    val title = call.argument<String>("title")?.trim().orEmpty()
                    val bytes = call.argument<ByteArray>("bytes")
                    if (bytes == null || bytes.isEmpty() || bytes.size > MAX_IMAGE_BYTES) {
                        result.error("INVALID_PAYLOAD", "分享图片为空或超过 32 MiB 限制", null)
                        return@setMethodCallHandler
                    }
                    val (mimeType, ext) = resolveImageMimeAndExt(rawName, rawMime)
                    val safeName = sanitizeFlatImageName(rawName, ext)
                    val appPkg = applicationContext.packageName
                    val baseCacheDir = applicationContext.cacheDir
                    ioPool.execute {
                        try {
                            val sharedDir = File(baseCacheDir, ShareFileProvider.SHARED_DIR_NAME)
                            if (!sharedDir.exists() && !sharedDir.mkdirs() && !sharedDir.exists()) {
                                throw IllegalStateException("无法创建图片分享缓存目录")
                            }
                            val cutoff = System.currentTimeMillis() - SHARE_CACHE_TTL_MS
                            sharedDir.listFiles()?.forEach { file ->
                                if (file.isFile && file.lastModified() < cutoff) {
                                    runCatching { file.delete() }
                                }
                            }
                            val targetFile = File(sharedDir, safeName)
                            FileOutputStream(targetFile).use { out ->
                                out.write(bytes)
                                out.flush()
                            }
                            val uri = Uri.parse("content://$appPkg.shareprovider/$safeName")
                            runOnUiThread {
                                if (isFinishing || isDestroyed) {
                                    result.success(false)
                                    return@runOnUiThread
                                }
                                try {
                                    val sendIntent = Intent(Intent.ACTION_SEND).apply {
                                        type = mimeType
                                        putExtra(Intent.EXTRA_STREAM, uri)
                                        if (title.isNotBlank()) {
                                            putExtra(Intent.EXTRA_SUBJECT, title)
                                        }
                                        clipData = ClipData.newRawUri("", uri)
                                        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                                    }
                                    val chooser = Intent.createChooser(
                                        sendIntent,
                                        title.ifBlank { "分享漫画图片" },
                                    )
                                    startActivity(chooser)
                                    result.success(true)
                                } catch (e: Exception) {
                                    result.error("SHARE_FAILED", e.message ?: "拉起系统分享失败", null)
                                }
                            }
                        } catch (e: Exception) {
                            runOnUiThread {
                                result.error("SHARE_IO_FAILED", e.message ?: "写入分享临时文件失败", null)
                            }
                        }
                    }
                }
                "isUnmeteredWifi" -> {
                    result.success(checkIsUnmeteredWifi())
                }
                "updateProgressNotification" -> {
                    val id = call.argument<Number>("id")?.toInt() ?: 0
                    val title = call.argument<String>("title").orEmpty()
                    val body = call.argument<String>("body").orEmpty()
                    val progress = call.argument<Number>("progress")?.toInt() ?: -1
                    val maxProgress = call.argument<Number>("maxProgress")?.toInt() ?: 0
                    val ongoing = call.argument<Boolean>("ongoing") ?: false
                    val dismiss = call.argument<Boolean>("dismiss") ?: false
                    handleProgressNotification(
                        id = id,
                        title = title,
                        body = body,
                        progress = progress,
                        maxProgress = maxProgress,
                        ongoing = ongoing,
                        dismiss = dismiss,
                    )
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        val keyCode = event.keyCode
        if (
            interceptVolumeKeys &&
            (keyCode == KeyEvent.KEYCODE_VOLUME_UP || keyCode == KeyEvent.KEYCODE_VOLUME_DOWN)
        ) {
            when (event.action) {
                KeyEvent.ACTION_DOWN -> {
                    val now = SystemClock.uptimeMillis()
                    if (event.repeatCount == 0 || now - lastVolumeDispatchAtMs >= VOLUME_REPEAT_THROTTLE_MS) {
                        lastVolumeDispatchAtMs = now
                        val direction = if (keyCode == KeyEvent.KEYCODE_VOLUME_UP) "up" else "down"
                        if (!isFinishing && !isDestroyed) {
                            try {
                                storageChannel?.invokeMethod(
                                    "onVolumeKey",
                                    mapOf("direction" to direction),
                                )
                            } catch (_: Exception) {
                                // 页面切换或引擎分离阶段安全忽略。
                            }
                        }
                    }
                    return true
                }
                KeyEvent.ACTION_UP -> {
                    lastVolumeDispatchAtMs = 0L
                    return true
                }
                else -> return true
            }
        }
        return super.dispatchKeyEvent(event)
    }

    override fun onPause() {
        // 退入后台时不主动永久清零 interceptVolumeKeys 配置，仅清理连发节流时间戳。
        lastVolumeDispatchAtMs = 0L
        super.onPause()
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        when (requestCode) {
            DevicePrivacy.REQUEST_AUTH -> {
                privacy.finish(resultCode == Activity.RESULT_OK)
                return
            }
            ExchangeBridge.REQUEST_PICK, ExchangeBridge.REQUEST_SAVE -> {
                exchange.onResult(requestCode, resultCode, data)
                return
            }
            REQ_EXPORT_BACKUP -> {
                val callback = pendingExportResult
                val payload = pendingExportBytes
                pendingExportResult = null
                pendingExportBytes = null
                if (callback == null) return
                val uri: Uri? = if (resultCode == Activity.RESULT_OK) data?.data else null
                if (uri == null || payload == null) {
                    callback.success(false)
                    return
                }
                ioPool.execute {
                    try {
                        val stream = contentResolver.openOutputStream(uri, "wt")
                            ?: contentResolver.openOutputStream(uri)
                            ?: throw IllegalStateException("无法写入目标文件")
                        stream.use { out ->
                            out.write(payload)
                            out.flush()
                        }
                        runOnUiThread { callback.success(true) }
                    } catch (e: Exception) {
                        runOnUiThread {
                            callback.error("EXPORT_FAILED", e.message ?: "写入备份文件失败", null)
                        }
                    }
                }
                return
            }
            REQ_IMPORT_BACKUP -> {
                val callback = pendingImportResult
                pendingImportResult = null
                if (callback == null) return
                val uri: Uri? = if (resultCode == Activity.RESULT_OK) data?.data else null
                if (uri == null) {
                    callback.success(null)
                    return
                }
                ioPool.execute {
                    try {
                        val stream = contentResolver.openInputStream(uri)
                            ?: throw IllegalStateException("无法读取所选备份文件")
                        val bytes = stream.use { input ->
                            val buf = ByteArrayOutputStream()
                            val chunk = ByteArray(16 * 1024)
                            var total = 0
                            while (true) {
                                val n = input.read(chunk)
                                if (n < 0) break
                                total += n
                                if (total > MAX_BACKUP_BYTES) {
                                    throw IllegalArgumentException("备份文件超过 16 MiB 安全上限")
                                }
                                buf.write(chunk, 0, n)
                            }
                            buf.toByteArray()
                        }
                        runOnUiThread { callback.success(bytes) }
                    } catch (e: Exception) {
                        runOnUiThread {
                            callback.error("IMPORT_FAILED", e.message ?: "读取备份文件失败", null)
                        }
                    }
                }
                return
            }
            REQ_SAVE_IMAGE -> {
                val callback = pendingSaveImageResult
                val payload = pendingSaveImageBytes
                pendingSaveImageResult = null
                pendingSaveImageBytes = null
                if (callback == null) return
                val uri: Uri? = if (resultCode == Activity.RESULT_OK) data?.data else null
                if (uri == null || payload == null) {
                    callback.success(false)
                    return
                }
                ioPool.execute {
                    try {
                        val stream = contentResolver.openOutputStream(uri, "wt")
                            ?: contentResolver.openOutputStream(uri)
                            ?: throw IllegalStateException("无法写入目标图片文件")
                        stream.use { out ->
                            out.write(payload)
                            out.flush()
                        }
                        runOnUiThread { callback.success(true) }
                    } catch (e: Exception) {
                        runOnUiThread {
                            callback.error("SAVE_IMAGE_FAILED", e.message ?: "保存图片文件失败", null)
                        }
                    }
                }
                return
            }
        }
        @Suppress("DEPRECATION")
        super.onActivityResult(requestCode, resultCode, data)
    }

    override fun onDestroy() {
        interceptVolumeKeys = false
        privacy.finish(false)
        exchange.dispose()
        storageChannel?.setMethodCallHandler(null)
        storageChannel = null
        pendingExportResult = null
        pendingExportBytes = null
        pendingImportResult = null
        pendingSaveImageResult = null
        pendingSaveImageBytes = null
        ioPool.shutdown()
        super.onDestroy()
    }

    private fun hasPendingDocumentPicker(): Boolean {
        return exchange.selecting || privacy.authenticating ||
            pendingExportResult != null || pendingImportResult != null ||
            pendingSaveImageResult != null
    }

    private fun resolveImageMimeAndExt(rawFileName: String, rawMimeType: String): Pair<String, String> {
        val lowerMime = rawMimeType.trim().lowercase(Locale.ROOT)
        val lowerName = rawFileName.trim().lowercase(Locale.ROOT)
        return when {
            lowerMime == "image/jpeg" || lowerMime == "image/jpg" -> "image/jpeg" to ".jpg"
            lowerMime == "image/webp" -> "image/webp" to ".webp"
            lowerMime == "image/gif" -> "image/gif" to ".gif"
            lowerMime == "image/png" -> "image/png" to ".png"
            lowerName.endsWith(".jpg") || lowerName.endsWith(".jpeg") -> "image/jpeg" to ".jpg"
            lowerName.endsWith(".webp") -> "image/webp" to ".webp"
            lowerName.endsWith(".gif") -> "image/gif" to ".gif"
            lowerName.endsWith(".png") -> "image/png" to ".png"
            lowerMime.startsWith("image/") -> lowerMime to ".png"
            else -> "image/png" to ".png"
        }
    }

    private fun sanitizeFlatImageName(rawFileName: String, ext: String): String {
        val leaf = rawFileName.trim()
            .substringAfterLast('/')
            .substringAfterLast('\\')
        val dotIndex = leaf.lastIndexOf('.')
        val rawStem = if (dotIndex > 0) leaf.substring(0, dotIndex) else leaf
        val cleanedStem = buildString(rawStem.length) {
            var prevUnderscore = false
            for (ch in rawStem) {
                val safe = (ch in 'a'..'z') ||
                    (ch in 'A'..'Z') ||
                    (ch in '0'..'9') ||
                    ch == '-' ||
                    ch == '_' ||
                    (ch in '\u4e00'..'\u9fff')
                if (safe) {
                    append(ch)
                    prevUnderscore = (ch == '_')
                } else if (!prevUnderscore && isNotEmpty()) {
                    append('_')
                    prevUnderscore = true
                }
            }
        }.trim('_', '-').take(64)
        val finalStem = if (cleanedStem.isNotEmpty()) cleanedStem else "jovecomic_page"
        return "$finalStem$ext"
    }

    private fun checkIsUnmeteredWifi(): Boolean {
        return try {
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
                ?: return false
            val network = cm.activeNetwork ?: return false
            val caps = cm.getNetworkCapabilities(network) ?: return false
            val isWifiOrEthernet = caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
                caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)
            isWifiOrEthernet && caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
        } catch (_: Exception) {
            false
        }
    }

    private fun handleProgressNotification(
        id: Int,
        title: String,
        body: String,
        progress: Int,
        maxProgress: Int,
        ongoing: Boolean,
        dismiss: Boolean,
    ) {
        try {
            val notificationManager =
                getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
            if (!notificationManager.areNotificationsEnabled()) {
                return
            }
            if (dismiss) {
                notificationManager.cancel(id)
                return
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                if (notificationManager.getNotificationChannel(NOTIFICATION_CHANNEL_ID) == null) {
                    val channel = NotificationChannel(
                        NOTIFICATION_CHANNEL_ID,
                        NOTIFICATION_CHANNEL_NAME,
                        NotificationManager.IMPORTANCE_LOW,
                    ).apply {
                        description = "离线下载与书架追更进度提示"
                        setShowBadge(false)
                    }
                    notificationManager.createNotificationChannel(channel)
                }
            }
            val launchIntent = Intent(this, MainActivity::class.java).apply {
                action = Intent.ACTION_MAIN
                addCategory(Intent.CATEGORY_LAUNCHER)
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            }
            val contentIntent = PendingIntent.getActivity(
                this,
                id,
                launchIntent,
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(this, NOTIFICATION_CHANNEL_ID)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(this).setPriority(Notification.PRIORITY_LOW)
            }
            builder
                .setSmallIcon(R.drawable.app_icon)
                .setContentTitle(title)
                .setContentText(body)
                .setContentIntent(contentIntent)
                .setOnlyAlertOnce(true)
                .setOngoing(ongoing)
                .setAutoCancel(!ongoing)
            if (progress >= 0 && maxProgress > 0) {
                builder.setProgress(maxProgress, progress.coerceIn(0, maxProgress), false)
            } else {
                builder.setProgress(0, 0, false)
            }
            notificationManager.notify(id, builder.build())
        } catch (_: Exception) {
            // 未授予通知权限（含 Android 13+）或系统受限时静默返回，绝不抛异常或强弹权限框。
        }
    }
}
