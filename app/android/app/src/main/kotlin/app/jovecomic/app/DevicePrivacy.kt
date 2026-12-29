package app.jovecomic.app

import android.app.Activity
import android.app.KeyguardManager
import android.os.Build
import android.view.WindowManager
import io.flutter.plugin.common.MethodChannel

internal class DevicePrivacy(private val activity: Activity) {
    companion object {
        const val REQUEST_AUTH = 4112
    }

    private var authentication: MethodChannel.Result? = null
    val authenticating: Boolean get() = authentication != null

    fun setScreen(enabled: Boolean?, result: MethodChannel.Result) {
        if (enabled == null) {
            result.error("INVALID_PAYLOAD", "缺少屏幕保护开关", null)
            return
        }
        try {
            val flag = WindowManager.LayoutParams.FLAG_SECURE
            if (enabled) activity.window.addFlags(flag) else activity.window.clearFlags(flag)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                activity.setRecentsScreenshotEnabled(!enabled)
            }
        } catch (_: RuntimeException) {
            result.error("PRIVACY_FAILED", "无法切换系统屏幕保护", null)
            return
        }
        result.success(null)
    }

    // 使用系统设置提供的确认页，兼容 API 24，不向应用回传任何凭据内容。
    @Suppress("DEPRECATION")
    fun authenticate(result: MethodChannel.Result) {
        if (authenticating || activity.isFinishing || activity.isDestroyed) {
            result.success(false)
            return
        }
        authentication = result
        try {
            val manager = activity.getSystemService(KeyguardManager::class.java)
            val intent = manager?.takeIf { it.isDeviceSecure }?.createConfirmDeviceCredentialIntent(
                "解锁 JoveComic", "请使用设备锁屏凭据确认身份",
            )
            if (intent == null) finish(false) else activity.startActivityForResult(intent, REQUEST_AUTH)
        } catch (_: RuntimeException) {
            finish(false)
        }
    }

    fun finish(verified: Boolean) {
        val result = authentication ?: return
        authentication = null
        result.success(verified)
    }
}
