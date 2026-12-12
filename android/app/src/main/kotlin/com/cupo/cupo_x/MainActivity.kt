package com.cupo.cupo_x

import android.app.UiModeManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.media.AudioManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import kotlin.math.roundToInt

class MainActivity : FlutterActivity() {
    companion object {
        private const val DEVICE_CHANNEL = "com.cupo.x/device"
        private const val PLAYER_CONTROLS_CHANNEL = "com.cupo.x/player_controls"
        private const val UPDATER_CHANNEL = "com.cupo.x/updater"
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, DEVICE_CHANNEL)
            .setMethodCallHandler { call, result ->
                if (call.method == "isAndroidTv") {
                    result.success(detectAndroidTv())
                } else {
                    result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, PLAYER_CONTROLS_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "beginSession", "endSession" -> result.success(null)
                    "getBrightness" -> result.success(readScreenBrightness())
                    "setBrightness" -> {
                        val raw = (call.argument<Number>("brightness"))?.toDouble() ?: 0.5
                        val clamped = raw.coerceIn(0.0, 1.0).toFloat()
                        applyScreenBrightness(clamped)
                        result.success(null)
                    }
                    "resetBrightness" -> {
                        applyScreenBrightness(WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE)
                        result.success(null)
                    }
                    "getVolume" -> result.success(readMusicVolume())
                    "setVolume" -> {
                        val raw = (call.argument<Number>("volume"))?.toDouble() ?: 0.5
                        applyMusicVolume(raw.coerceIn(0.0, 1.0))
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, UPDATER_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "getPrimaryAbi" -> {
                        val abi = Build.SUPPORTED_ABIS.firstOrNull() ?: ""
                        result.success(abi)
                    }
                    "canRequestPackageInstalls" -> {
                        val allowed = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            packageManager.canRequestPackageInstalls()
                        } else {
                            true
                        }
                        result.success(allowed)
                    }
                    "openUnknownSourcesSettings" -> {
                        openUnknownSourcesSettings()
                        result.success(true)
                    }
                    "installApk" -> {
                        val path = (call.argument<String>("path") ?: "").trim()
                        result.success(installApkFile(path))
                    }
                    "openUrl" -> {
                        val url = (call.argument<String>("url") ?: "").trim()
                        result.success(openExternalUrl(url))
                    }
                    "setKeepScreenOn" -> {
                        val enabled = call.argument<Boolean>("enabled") ?: false
                        applyKeepScreenOn(enabled)
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun applyKeepScreenOn(enabled: Boolean) {
        runOnUiThread {
            try {
                if (enabled) {
                    window?.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                } else {
                    window?.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                }
            } catch (_: Throwable) {
                // Ignore window flag restrictions on unsupported OEM ROMs.
            }
        }
    }

    private fun openUnknownSourcesSettings() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        try {
            val intent = Intent(
                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                Uri.parse("package:$packageName")
            ).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(intent)
        } catch (_: Throwable) {
            // Fallback to general app details if OEM TV lacks unknown-sources intent.
            try {
                val fallback = Intent(
                    Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                    Uri.parse("package:$packageName")
                ).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                startActivity(fallback)
            } catch (_: Throwable) {
                // Ignore if device blocks settings intents.
            }
        }
    }

    private fun installApkFile(path: String): String {
        if (path.isEmpty()) return "invalid_path"
        val apkFile = File(path)
        if (!apkFile.isFile) return "file_not_found"

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            !packageManager.canRequestPackageInstalls()
        ) {
            openUnknownSourcesSettings()
            return "permission_required"
        }

        return try {
            val uri = FileProvider.getUriForFile(
                this,
                "$packageName.fileprovider",
                apkFile
            )
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, "application/vnd.android.package-archive")
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            startActivity(intent)
            "launched"
        } catch (e: Throwable) {
            "error:${e.message ?: "unknown"}"
        }
    }

    private fun openExternalUrl(url: String): Boolean {
        if (url.isEmpty()) return false
        return try {
            val intent = Intent(Intent.ACTION_VIEW, Uri.parse(url)).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(intent)
            true
        } catch (_: Throwable) {
            false
        }
    }

    private fun readScreenBrightness(): Double {
        try {
            val current = window?.attributes?.screenBrightness ?: -1f
            if (current >= 0f) {
                return current.coerceIn(0f, 1f).toDouble()
            }
            val sysRaw = Settings.System.getInt(
                contentResolver,
                Settings.System.SCREEN_BRIGHTNESS,
                128
            )
            val maxResId = resources.getIdentifier(
                "config_screenBrightnessSettingMaximum",
                "integer",
                "android"
            )
            var maxVal = if (maxResId != 0) {
                try {
                    resources.getInteger(maxResId)
                } catch (_: Throwable) {
                    255
                }
            } else {
                255
            }
            if (maxVal <= 0) maxVal = 255
            if (sysRaw > maxVal) {
                maxVal = if (sysRaw <= 2047) 2047 else 4095
            }
            return (sysRaw.toDouble() / maxVal.toDouble()).coerceIn(0.0, 1.0)
        } catch (_: Throwable) {
            return 0.5
        }
    }

    private fun applyScreenBrightness(value: Float) {
        runOnUiThread {
            try {
                val win = window ?: return@runOnUiThread
                val attrs = win.attributes
                attrs.screenBrightness = value
                win.attributes = attrs
            } catch (_: Throwable) {
                // Ignore window attribute errors on unsupported ROMs.
            }
        }
    }

    private fun readMusicVolume(): Double {
        return try {
            val audioManager = getSystemService(Context.AUDIO_SERVICE) as? AudioManager
                ?: return 0.5
            val maxVol = audioManager.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
            if (maxVol <= 0) return 0.5
            val curVol = audioManager.getStreamVolume(AudioManager.STREAM_MUSIC)
            (curVol.toDouble() / maxVol.toDouble()).coerceIn(0.0, 1.0)
        } catch (_: Throwable) {
            0.5
        }
    }

    private fun applyMusicVolume(normalized: Double) {
        try {
            val audioManager = getSystemService(Context.AUDIO_SERVICE) as? AudioManager
                ?: return
            val maxVol = audioManager.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
            if (maxVol <= 0) return
            val target = (normalized * maxVol).roundToInt().coerceIn(0, maxVol)
            audioManager.setStreamVolume(AudioManager.STREAM_MUSIC, target, 0)
        } catch (_: Throwable) {
            // Ignore audio manager restrictions.
        }
    }

    private fun detectAndroidTv(): Boolean {
        val uiModeManager = getSystemService(Context.UI_MODE_SERVICE) as? UiModeManager
        if (uiModeManager?.currentModeType == Configuration.UI_MODE_TYPE_TELEVISION) {
            return true
        }
        val pm = packageManager
        if (pm.hasSystemFeature(PackageManager.FEATURE_LEANBACK)) {
            return true
        }
        // Many Chinese Android 9 TVs / set-top boxes omit FEATURE_LEANBACK but
        // report no touchscreen hardware.
        if (!pm.hasSystemFeature(PackageManager.FEATURE_TOUCHSCREEN)) {
            return true
        }
        return false
    }

    override fun onFlutterUiDisplayed() {
        super.onFlutterUiDisplayed()
        disableDefaultFocusHighlights(window?.decorView)
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) {
            disableDefaultFocusHighlights(window?.decorView)
        }
    }

    private fun disableDefaultFocusHighlights(view: View?) {
        if (view == null || Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        view.defaultFocusHighlightEnabled = false
        if (view is ViewGroup) {
            for (i in 0 until view.childCount) {
                disableDefaultFocusHighlights(view.getChildAt(i))
            }
        }
    }
}
