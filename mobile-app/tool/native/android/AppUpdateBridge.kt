package io.u30air.u30air_app

import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.core.content.FileProvider
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File

class AppUpdateBridge(private val activity: Activity) {
    private companion object {
        const val CHANNEL_NAME = "io.u30air/app_updater"
        const val SHARE_CHANNEL_NAME = "io.u30air/file_share"
        const val UPDATE_CACHE_SUBDIR = "u30_updates"
        const val RECORDINGS_SUBDIR = "u30air_call_recs"
        const val APK_MIME = "application/vnd.android.package-archive"
    }

    private var channel: MethodChannel? = null
    private var shareChannel: MethodChannel? = null

    fun attach(flutterEngine: FlutterEngine) {
        channel?.setMethodCallHandler(null)
        channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL_NAME).also { ch ->
            ch.setMethodCallHandler { call, result -> handleCall(call, result) }
        }
        shareChannel?.setMethodCallHandler(null)
        shareChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, SHARE_CHANNEL_NAME).also { ch ->
            ch.setMethodCallHandler { call, result -> handleShareCall(call, result) }
        }
    }

    fun dispose() {
        shareChannel?.setMethodCallHandler(null)
        shareChannel = null
        channel?.setMethodCallHandler(null)
        channel = null
    }

    private fun handleShareCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method != "shareFile") {
            result.notImplemented()
            return
        }
        val rawPath = call.argument<String>("path")?.trim() ?: ""
        val mimeType = call.argument<String>("mimeType")?.trim().takeUnless { it.isNullOrEmpty() } ?: "audio/wav"
        val title = call.argument<String>("title")?.trim().takeUnless { it.isNullOrEmpty() } ?: "分享本地录音"
        if (rawPath.isEmpty()) {
            result.success(false)
            return
        }
        try {
            val allowedRoots = listOf(
                File(activity.filesDir, RECORDINGS_SUBDIR).canonicalFile,
                File(activity.cacheDir, RECORDINGS_SUBDIR).canonicalFile,
            )
            val target = File(rawPath).canonicalFile
            val insideAllowed = allowedRoots.any { root -> target.path.startsWith(root.path + File.separator) }
            if (!insideAllowed || !target.isFile || !target.name.endsWith(".wav", ignoreCase = true)) {
                result.error("INVALID_PATH", "录音文件路径不安全或文件不存在", null)
                return
            }
            val uri = FileProvider.getUriForFile(activity, "${activity.packageName}.fileprovider", target)
            val send = Intent(Intent.ACTION_SEND).apply {
                type = mimeType
                putExtra(Intent.EXTRA_STREAM, uri)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            val chooser = Intent.createChooser(send, title).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            activity.startActivity(chooser)
            result.success(true)
        } catch (e: Exception) {
            result.error("SHARE_FAILED", e.message ?: "无法调起系统分享", null)
        }
    }

    private fun updateCacheDir(): File {
        val dir = File(activity.cacheDir, UPDATE_CACHE_SUBDIR)
        if (!dir.exists()) {
            dir.mkdirs()
        }
        return dir
    }

    private fun canInstallPackages(): Boolean {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            activity.packageManager.canRequestPackageInstalls()
        } else {
            true
        }
    }

    private fun handleCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "getAppInfo" -> {
                try {
                    val pm = activity.packageManager
                    val info = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                        pm.getPackageInfo(activity.packageName, PackageManager.PackageInfoFlags.of(0))
                    } else {
                        @Suppress("DEPRECATION")
                        pm.getPackageInfo(activity.packageName, 0)
                    }
                    val buildNumber = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                        info.longVersionCode
                    } else {
                        @Suppress("DEPRECATION")
                        info.versionCode.toLong()
                    }
                    result.success(
                        mapOf(
                            "versionName" to (info.versionName ?: ""),
                            "buildNumber" to buildNumber,
                            "supportedAbis" to Build.SUPPORTED_ABIS.toList(),
                            "cacheDir" to updateCacheDir().absolutePath,
                            "canRequestPackageInstalls" to canInstallPackages(),
                        )
                    )
                } catch (e: Exception) {
                    result.error("APP_INFO_FAILED", e.message ?: "无法读取应用版本信息", null)
                }
            }

            "openInstallPermissionSettings" -> {
                if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
                    result.success(true)
                    return
                }
                try {
                    val intent = Intent(
                        Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                        Uri.parse("package:${activity.packageName}")
                    ).apply {
                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    }
                    activity.startActivity(intent)
                    result.success(true)
                } catch (e: Exception) {
                    result.error("OPEN_SETTINGS_FAILED", e.message ?: "无法打开安装权限设置", null)
                }
            }

            "installApk" -> {
                val rawPath = call.argument<String>("path")?.trim() ?: ""
                if (rawPath.isEmpty()) {
                    result.error("INVALID_PATH", "安装包路径为空", null)
                    return
                }
                try {
                    val allowedRoot = updateCacheDir().canonicalFile
                    val target = File(rawPath).canonicalFile
                    val rootPrefix = allowedRoot.path + File.separator
                    if (!target.path.startsWith(rootPrefix) ||
                        !target.isFile ||
                        !target.name.endsWith(".apk", ignoreCase = true)
                    ) {
                        result.error("INVALID_PATH", "安装包路径不安全或文件不存在", null)
                        return
                    }
                    if (!canInstallPackages()) {
                        result.error("NEED_INSTALL_PERMISSION", "请先允许安装未知应用", null)
                        return
                    }
                    val authority = "${activity.packageName}.fileprovider"
                    val uri = FileProvider.getUriForFile(activity, authority, target)
                    val intent = Intent(Intent.ACTION_VIEW).apply {
                        setDataAndType(uri, APK_MIME)
                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    }
                    activity.startActivity(intent)
                    result.success(true)
                } catch (e: Exception) {
                    result.error("INSTALL_FAILED", e.message ?: "无法唤起系统安装器", null)
                }
            }

            "clearUpdateCache" -> {
                try {
                    val dir = updateCacheDir()
                    dir.listFiles()?.forEach { child ->
                        if (child.isFile && (child.name.endsWith(".apk", ignoreCase = true) ||
                                child.name.endsWith(".part", ignoreCase = true))
                        ) {
                            child.delete()
                        }
                    }
                    result.success(true)
                } catch (e: Exception) {
                    result.error("CLEAR_CACHE_FAILED", e.message ?: "清理更新缓存失败", null)
                }
            }

            else -> result.notImplemented()
        }
    }
}
