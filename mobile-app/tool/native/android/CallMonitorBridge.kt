package io.u30air.u30air_app

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

class CallMonitorBridge(private val activity: Activity) {
    private companion object {
        const val REQUEST_NOTIFICATIONS = 3032
    }

    private var channel: MethodChannel? = null
    private var pending: MethodChannel.Result? = null

    fun attach(engine: FlutterEngine) {
        channel = MethodChannel(engine.dartExecutor.binaryMessenger, "io.u30air/call_monitor").also {
            it.setMethodCallHandler { call, result ->
                when (call.method) {
                    "ensureNotificationPermission" -> requestPermission(result)
                    "start" -> result.success(start(call))
                    "stop" -> {
                        if (stop()) result.success(null)
                        else result.error("STOP_FAILED", "无法停止来电监听", null)
                    }
                    "getStatus" -> result.success(CallMonitorRuntime.status())
                    else -> result.notImplemented()
                }
            }
        }
    }

    private fun permitted() = Build.VERSION.SDK_INT < 33 ||
        activity.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED

    private fun requestPermission(result: MethodChannel.Result) {
        when {
            permitted() -> {
                CallMonitorRuntime.permissionGranted()
                result.success(true)
            }
            pending != null || activity.isFinishing || activity.isDestroyed -> result.success(false)
            else -> {
                pending = result
                try {
                    activity.requestPermissions(
                        arrayOf(Manifest.permission.POST_NOTIFICATIONS), REQUEST_NOTIFICATIONS
                    )
                } catch (_: RuntimeException) {
                    finishPermission(false)
                }
            }
        }
    }

    fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ): Boolean {
        if (requestCode != REQUEST_NOTIFICATIONS) return false
        val index = permissions.indexOf(Manifest.permission.POST_NOTIFICATIONS)
        finishPermission(grantResults.getOrNull(index) == PackageManager.PERMISSION_GRANTED && permitted())
        return true
    }

    private fun finishPermission(granted: Boolean) {
        val result = pending ?: return
        pending = null
        if (granted) CallMonitorRuntime.permissionGranted()
        else stop("未获得通知权限，来电监听已停止", denied = true)
        result.success(granted)
    }

    private fun start(call: MethodCall): Boolean {
        if (!permitted()) {
            stop("未获得通知权限，无法开启来电监听", denied = true)
            return false
        }
        return try {
            val config = CallMonitorRuntime.Config(
                url = call.argument<String>("baseUrl").orEmpty().trim(),
                bearerToken = call.argument<String>("bearerToken").orEmpty(),
                trustLevel = call.argument<String>("trustLevel").orEmpty(),
                pinnedSha256 = call.argument<String>("pinnedCertSha256")?.trim(),
                expectedDeviceId = call.argument<String>("expectedDeviceId").orEmpty(),
                deviceName = call.argument<String>("deviceName") ?: "U30Air",
                customHeaders = call.argument<Map<String, String>>("customHeaders").orEmpty().toMap(),
                lockScreenPrivate = call.argument<Boolean>("lockScreenPrivate") ?: true
            )
            require(config.url.isNotBlank() && config.bearerToken.isNotBlank())
            require(config.bearerToken.all { it.code in 33..126 })
            config.endpoint()
            CallMonitorRuntime.begin(config)
            val intent = Intent(activity, CallMonitorService::class.java)
                .setAction(CallMonitorService.ACTION_START)
            val component = if (Build.VERSION.SDK_INT >= 26) {
                activity.startForegroundService(intent)
            } else {
                activity.startService(intent)
            }
            checkNotNull(component)
            true
        } catch (_: Exception) {
            stop("无法开启来电监听，请检查连接设置和系统权限")
            false
        }
    }

    private fun stop(error: String? = null, denied: Boolean = false): Boolean {
        CallMonitorRuntime.stop(error, denied)
        return try {
            activity.stopService(Intent(activity, CallMonitorService::class.java))
            true
        } catch (_: RuntimeException) {
            false
        }
    }

    fun dispose() {
        channel?.setMethodCallHandler(null)
        channel = null
        val result = pending
        pending = null
        result?.success(false)
    }
}
