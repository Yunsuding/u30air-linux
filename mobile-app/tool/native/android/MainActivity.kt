// U30AIR_MANAGED_MAIN_ACTIVITY
package io.u30air.u30air_app

import android.content.Intent
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var voiceBridge: VoiceAudioBridge? = null
    private var recordingBridge: RecordingPlayerBridge? = null
    private var monitorBridge: CallMonitorBridge? = null
    private var updateBridge: AppUpdateBridge? = null
    private var deepLinkChannel: MethodChannel? = null
    private var initialDeepLink: String? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        intent?.dataString?.takeIf { it.startsWith("u30air://", ignoreCase = true) }?.let {
            initialDeepLink = it
        }
        voiceBridge?.dispose()
        voiceBridge = VoiceAudioBridge(this).also { it.attach(flutterEngine) }
        recordingBridge?.dispose()
        recordingBridge = RecordingPlayerBridge(this).also { it.attach(flutterEngine) }
        monitorBridge?.dispose()
        monitorBridge = CallMonitorBridge(this).also { it.attach(flutterEngine) }
        updateBridge?.dispose()
        updateBridge = AppUpdateBridge(this).also { it.attach(flutterEngine) }
        deepLinkChannel?.setMethodCallHandler(null)
        deepLinkChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "io.u30air/deep_link"
        ).also { ch ->
            ch.setMethodCallHandler { call, result ->
                when (call.method) {
                    "getInitialLink" -> {
                        val link = initialDeepLink
                        initialDeepLink = null
                        result.success(link)
                    }
                    else -> result.notImplemented()
                }
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        val raw = intent.dataString ?: return
        if (!raw.startsWith("u30air://", ignoreCase = true)) return
        val ch = deepLinkChannel
        if (ch != null) {
            ch.invokeMethod("onLink", raw)
        } else {
            initialDeepLink = raw
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        if (voiceBridge?.onRequestPermissionsResult(requestCode, permissions, grantResults) == true) {
            return
        }
        if (monitorBridge?.onRequestPermissionsResult(requestCode, permissions, grantResults) == true) {
            return
        }
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }

    override fun onDestroy() {
        deepLinkChannel?.setMethodCallHandler(null)
        deepLinkChannel = null
        updateBridge?.dispose()
        updateBridge = null
        monitorBridge?.dispose()
        monitorBridge = null
        recordingBridge?.dispose()
        recordingBridge = null
        voiceBridge?.dispose()
        voiceBridge = null
        super.onDestroy()
    }
}
