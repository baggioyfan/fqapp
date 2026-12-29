package com.fqapp.fqapp

import android.app.PictureInPictureParams
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.graphics.Rect
import android.os.Build
import android.util.Rational
import android.view.KeyEvent
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterShellArgs
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    // 音量键翻页桥。Dart 侧在阅读页且开启“音量键翻页”时通过 setEnabled(true)
    // 通知原生拦截音量键，原生 dispatchKeyEvent 吃掉按键（系统音量不再变化）并通过
    // volumeKey 回调让 Dart 翻页。该方案在原生层拦截，不受 Flutter 生命周期
    // 过渡事件漏发导致的 HardwareKeyboard 派发丢失影响。
    private var volumeKeyEnabled = false
    private var volumeChannel: MethodChannel? = null
    private var rendererChannel: MethodChannel? = null
    private var pictureInPictureChannel: MethodChannel? = null
    private var pictureInPictureAutoEnter = false
    private var pictureInPictureParams: PictureInPictureParams? = null
    private var lastPictureInPictureUpdate: PictureInPictureUpdate? = null

    private data class PictureInPictureUpdate(
        val aspectRatio: Rational,
        val sourceRect: Rect?,
        val auto: Boolean,
    )

    override fun getFlutterShellArgs(): FlutterShellArgs = super.getFlutterShellArgs().also {
        // Runs before the engine/FlutterLoader starts; configureFlutterEngine is
        // too late to select the process-wide rendering backend.
        RendererCompatibility.configure(this, it)
    }

    private var updates: AndroidUpdate? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        updates = AndroidUpdate(this, flutterEngine.dartExecutor.binaryMessenger)

        // Native ExoPlayer host for DRM short dramas (CENC streaming decrypt).
        flutterEngine.plugins.add(NativePlayerPlugin())
        flutterEngine.plugins.add(ReaderDevicePlugin())
        // 全屏播放用 WindowInsetsController 隐藏系统栏；immersiveSticky 在
        // target SDK 36 的 edge-to-edge 下已不生效（issue #176）。
        flutterEngine.plugins.add(PlayerSystemUiPlugin())
        flutterEngine.plugins.add(SystemTtsPlugin())
        flutterEngine.plugins.add(LocalBookPickerPlugin())
        flutterEngine.plugins.add(LibraryBackupPlugin())
        // WebDAV 密码：密钥库加密后再落 SharedPreferences，见 SecretStorePlugin。
        flutterEngine.plugins.add(SecretStorePlugin())
        flutterEngine.plugins.add(FanqieAccountPlugin())
        // 官方系统分享是 Intent.ACTION_SEND；没有可分享的应用时回 false。
        flutterEngine.plugins.add(SharePlugin())
        // 整本 TXT 导出：MediaStore.Downloads 或应用外部目录，见 DownloadsPlugin。
        flutterEngine.plugins.add(DownloadsPlugin())
        // 海信墨水屏整屏刷新（压残影）：反射调用厂商 EPD 接口。
        flutterEngine.plugins.add(EinkRefreshPlugin())
        // 小米澎湃 OS 公平运行内存：收 TRIM/KILL 广播，转发 Dart 处理后回系统。
        flutterEngine.plugins.add(FairMemoryPlugin())

        rendererChannel =
            MethodChannel(
                flutterEngine.dartExecutor.binaryMessenger,
                "fqapp/renderer",
            ).also { channel ->
                channel.setMethodCallHandler { call, result ->
                    when (call.method) {
                        "hasHardwareGles2" ->
                            result.success(RendererCompatibility.hasHardwareGles2(this))

                        else -> result.notImplemented()
                    }
                }
            }

        pictureInPictureChannel =
            MethodChannel(
                flutterEngine.dartExecutor.binaryMessenger,
                "app/pip",
            ).also { channel ->
                channel.setMethodCallHandler { call, result ->
                    when (call.method) {
                        "supported" -> {
                            result.success(
                                Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                                    packageManager.hasSystemFeature(
                                        PackageManager.FEATURE_PICTURE_IN_PICTURE,
                                    ),
                            )
                        }

                        "enter" -> {
                            result.success(enterPictureInPictureSafely())
                        }

                        "update" -> updatePictureInPicture(call.arguments, result)

                        else -> result.notImplemented()
                    }
                }
            }

        // 音量键翻页通道：Dart -> 原生 setEnabled 控制是否拦截；原生 -> Dart
        // volumeKey 回调翻页方向（+1 下一页 / -1 上一页）。
        volumeChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "fqapp/volume-key",
        ).also { ch ->
            ch.setMethodCallHandler { call, result ->
                when (call.method) {
                    "setEnabled" -> {
                        volumeKeyEnabled = call.arguments as? Boolean ?: false
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }
    }


    private fun updatePictureInPicture(arguments: Any?, result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            result.success(false)
            return
        }
        val values = arguments as? Map<*, *> ?: run {
            result.error("BAD_ARGUMENT", "Expected PiP parameters", null)
            return
        }
        val width = (values["width"] as? Number)?.toInt() ?: 0
        val height = (values["height"] as? Number)?.toInt() ?: 0
        if (width <= 0 || height <= 0) {
            result.error("BAD_ARGUMENT", "Expected positive video dimensions", null)
            return
        }
        val auto = values["auto"] as? Boolean ?: false
        val sourceRect = (values["sourceRect"] as? Map<*, *>)?.let { rect ->
            val left = (rect["left"] as? Number)?.toInt() ?: return@let null
            val top = (rect["top"] as? Number)?.toInt() ?: return@let null
            val right = (rect["right"] as? Number)?.toInt() ?: return@let null
            val bottom = (rect["bottom"] as? Number)?.toInt() ?: return@let null
            Rect(left, top, right, bottom).takeIf { it.width() > 0 && it.height() > 0 }
        }?.let(::Rect)
        val ratio = width.toDouble() / height
        val aspectRatio = when {
            ratio < 100.0 / 239.0 -> Rational(100, 239)
            ratio > 239.0 / 100.0 -> Rational(239, 100)
            else -> Rational(width, height)
        }
        val update = PictureInPictureUpdate(
            aspectRatio = aspectRatio,
            sourceRect = sourceRect,
            auto = Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && auto,
        )
        if (update == lastPictureInPictureUpdate) {
            pictureInPictureAutoEnter = auto
            result.success(true)
            return
        }

        try {
            val builder = PictureInPictureParams.Builder()
                .setAspectRatio(aspectRatio)
            sourceRect?.let(builder::setSourceRectHint)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                builder
                    .setAutoEnterEnabled(update.auto)
                    .setSeamlessResizeEnabled(false)
            }
            val params = builder.build()
            setPictureInPictureParams(params)
            pictureInPictureParams = params
            pictureInPictureAutoEnter = auto
            lastPictureInPictureUpdate = update
            result.success(true)
        } catch (_: Throwable) {
            result.success(false)
        }
    }

    private fun enterPictureInPictureSafely(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return false
        return try {
            enterPictureInPictureMode(pictureInPictureParams ?: return false)
        } catch (_: Throwable) {
            false
        }
    }

    override fun onPictureInPictureModeChanged(
        isInPictureInPictureMode: Boolean,
        newConfig: Configuration,
    ) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        pictureInPictureChannel?.invokeMethod("changed", isInPictureInPictureMode)
    }

    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        if (Build.VERSION.SDK_INT in Build.VERSION_CODES.O until Build.VERSION_CODES.S &&
            pictureInPictureAutoEnter
        ) {
            enterPictureInPictureSafely()
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        updates?.close()
        updates = null
        rendererChannel?.setMethodCallHandler(null)
        rendererChannel = null
        volumeChannel?.setMethodCallHandler(null)
        volumeChannel = null
        pictureInPictureChannel?.setMethodCallHandler(null)
        pictureInPictureChannel = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun dispatchKeyEvent(event: KeyEvent?): Boolean {
        if (volumeKeyEnabled && event != null) {
            val key = event.keyCode
            if (key == KeyEvent.KEYCODE_VOLUME_DOWN || key == KeyEvent.KEYCODE_VOLUME_UP) {
                // 仅在首次按下（非长按重复）触发一次翻页，避免按住连翻。
                if (event.action == KeyEvent.ACTION_DOWN && event.repeatCount == 0) {
                    val direction = if (key == KeyEvent.KEYCODE_VOLUME_DOWN) 1 else -1
                    volumeChannel?.invokeMethod("volumeKey", direction)
                }
                // 无论按下/抬起都吃掉音量键，系统音量面板不再弹出。
                return true
            }
        }
        return super.dispatchKeyEvent(event)
    }
}
