package io.u30air.u30air_app

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioDeviceCallback
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioRouting
import android.media.AudioTrack
import android.media.audiofx.AcousticEchoCanceler
import android.media.audiofx.NoiseSuppressor
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.view.WindowManager
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.util.ArrayDeque
import java.util.concurrent.atomic.AtomicBoolean

class VoiceAudioBridge(private val activity: Activity) {
    companion object {
        private const val AUDIO_CHANNEL = "io.u30air/voice_audio"
        private const val BROWSER_CHANNEL = "io.u30air/external_browser"
        private const val REQ_RECORD_AUDIO = 3031
        internal const val MAX_MIC_FRAMES = 8
        private const val MAX_PLAY_BACKLOG_MS = 400
        internal const val MAX_ZERO_READS = 50
        internal const val MAX_ZERO_WRITES = 100
        private const val MAX_DOWNLINK_BYTES = 20480
        internal const val ROUTE_CONFIRM_ATTEMPTS = 6
        internal const val ROUTE_CONFIRM_DELAY_MS = 25L
    }

    internal class SessionHandle(val id: Long) {
        val active = AtomicBoolean(true)
        val stopUnblocked = AtomicBoolean(false)
        val releaseLock = Object()
        var currentRecorder: AudioRecord? = null
        var currentAec: AcousticEchoCanceler? = null
        var currentNs: NoiseSuppressor? = null
        var currentTrack: AudioTrack? = null
        var captureExited = false
        var playExited = false
        var captureReleased = false
        var playReleased = false
        @Volatile
        var errorMessage: String? = null
    }

    internal val audioManager =
        activity.getSystemService(Context.AUDIO_SERVICE) as AudioManager
    internal val mainHandler = Handler(Looper.getMainLooper())
    private val stateLock = Any()
    internal val micLock = Object()
    internal val playLock = Object()
    internal val muted = AtomicBoolean(false)
    internal val micQueue = ArrayDeque<ByteArray>()
    internal val playQueue = ArrayDeque<Pair<Long, ByteArray>>()
    internal var playQueueBytes = 0
    internal var playGen: Long = 0L

    @Volatile
    internal var currentSession: SessionHandle? = null
    @Volatile
    internal var routeTrusted: Boolean = false
    @Volatile
    internal var expectedRoute: String? = null
    internal var sessionSeq: Long = 0L
    internal var micEpoch: Long = 0L
    internal var awaitingUnmuteFlush: Boolean = false
    internal var unmuteTargetEpoch: Long = 0L
    @Volatile
    internal var lastIoError: String? = null

    internal var focusRequest: AudioFocusRequest? = null
    @Volatile
    internal var focusChangeListener: AudioManager.OnAudioFocusChangeListener? = null
    internal var hasAudioFocus: Boolean = false
    internal var modeChangedToComm: Boolean = false
    internal var captureThread: Thread? = null
    internal var playbackThread: Thread? = null
    internal var sampleRateHz: Int = 8000
    private var pendingPermResult: MethodChannel.Result? = null
    internal var audioChannel: MethodChannel? = null
    private var browserChannel: MethodChannel? = null
    internal var deviceCallback: AudioDeviceCallback? = null
    internal var routingListener: AudioRouting.OnRoutingChangedListener? = null
    internal var routingListenerTrack: AudioTrack? = null
    internal var commDeviceListener: Any? = null

    fun attach(flutterEngine: FlutterEngine) {
        audioChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            AUDIO_CHANNEL
        ).also { ch ->
            ch.setMethodCallHandler { call, result -> handleAudioCall(call, result) }
        }
        browserChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            BROWSER_CHANNEL
        ).also { ch ->
            ch.setMethodCallHandler { call, result -> handleBrowserCall(call, result) }
        }
    }

    fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ): Boolean {
        if (requestCode != REQ_RECORD_AUDIO) return false
        if (permissions.isEmpty()) {
            // Malformed/unattributed empty permission result with non-empty grantResults must not consume pending request.
            if (grantResults.isNotEmpty()) return false
            val cb = synchronized(stateLock) {
                val prev = pendingPermResult ?: return false
                pendingPermResult = null
                prev
            }
            // Empty permissions + empty grantResults is Android's documented cancellation/interruption signal.
            cb.error("PERM_CANCELLED", "麦克风授权已取消或被系统中断", null)
            return true
        }
        val idx = permissions.indexOf(Manifest.permission.RECORD_AUDIO)
        if (idx < 0 || idx >= grantResults.size) return false
        val cb = synchronized(stateLock) {
            val prev = pendingPermResult ?: return false
            pendingPermResult = null
            prev
        }
        cb.success(grantResults[idx] == PackageManager.PERMISSION_GRANTED)
        return true
    }

    fun dispose() {
        closeSessionInternal()
        setKeepScreenOn(false)
        val cb = synchronized(stateLock) {
            val prev = pendingPermResult
            pendingPermResult = null
            prev
        }
        cb?.success(false)
        audioChannel?.setMethodCallHandler(null)
        browserChannel?.setMethodCallHandler(null)
        audioChannel = null
        browserChannel = null
    }

    /** Auto-lock would background the app and drop the voice session. */
    internal fun setKeepScreenOn(on: Boolean, onlyIfInactiveSession: SessionHandle? = null) {
        val apply = Runnable {
            if (onlyIfInactiveSession != null &&
                (currentSession !== onlyIfInactiveSession || onlyIfInactiveSession.active.get())
            ) {
                return@Runnable
            }
            val flag = WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON
            if (on) activity.window?.addFlags(flag) else activity.window?.clearFlags(flag)
        }
        if (Looper.myLooper() == Looper.getMainLooper()) {
            apply.run()
        } else {
            mainHandler.post(apply)
        }
    }

    private fun handleAudioCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "ensureMicPermission" -> {
                if (hasMicPermission()) {
                    result.success(true)
                    return
                }
                val busy = synchronized(stateLock) {
                    if (pendingPermResult != null) {
                        true
                    } else {
                        pendingPermResult = result
                        false
                    }
                }
                if (busy) {
                    result.error("BUSY", "麦克风授权请求正在进行中", null)
                    return
                }
                try {
                    ActivityCompat.requestPermissions(
                        activity,
                        arrayOf(Manifest.permission.RECORD_AUDIO),
                        REQ_RECORD_AUDIO
                    )
                } catch (e: Throwable) {
                    val cb = synchronized(stateLock) {
                        val prev = pendingPermResult
                        pendingPermResult = null
                        prev
                    }
                    cb?.error("PERM_FAILED", e.message ?: "无法发起麦克风授权请求", null)
                }
            }

            "openSession" -> {
                val rate = call.argument<Int>("sampleRateHz") ?: 0
                if (rate != 8000 && rate != 16000) {
                    result.error("BAD_RATE", "仅支持 8000 或 16000 Hz 采样率", null)
                    return
                }
                if (!hasMicPermission()) {
                    result.error("NO_PERMISSION", "未授予麦克风录音权限", null)
                    return
                }
                try {
                    openSessionInternal(rate)
                    setKeepScreenOn(true)
                    result.success(null)
                } catch (e: Throwable) {
                    closeSessionInternal()
                    setKeepScreenOn(false)
                    result.error("OPEN_FAILED", e.message ?: "无法打开原生语音通道", null)
                }
            }

            "drainMicPcm" -> {
                val s = currentSession
                val err = s?.errorMessage ?: lastIoError
                if ((s == null || !s.active.get()) && err != null) {
                    result.error("AUDIO_IO_FAILED", err, null)
                    return
                }
                val maxBytes = (call.argument<Int>("maxBytes") ?: 5120).coerceIn(0, 5120)
                result.success(drainMicInternal(maxBytes))
            }

            "playDownlinkPcm" -> {
                val s = currentSession
                val err = s?.errorMessage ?: lastIoError
                if ((s == null || !s.active.get()) && err != null) {
                    result.error("AUDIO_IO_FAILED", err, null)
                    return
                }
                val pcm = call.argument<ByteArray>("pcm")
                if (s != null &&
                    s.active.get() &&
                    routeTrusted &&
                    pcm != null &&
                    pcm.isNotEmpty() &&
                    pcm.size % 2 == 0 &&
                    pcm.size <= MAX_DOWNLINK_BYTES
                ) {
                    val maxPlayBytes = ((sampleRateHz * MAX_PLAY_BACKLOG_MS) / 1000) * 2
                    val payload = if (pcm.size > maxPlayBytes) {
                        val aligned = maxPlayBytes - (maxPlayBytes % 2)
                        pcm.copyOfRange(pcm.size - aligned, pcm.size)
                    } else {
                        pcm.copyOf()
                    }
                    synchronized(playLock) {
                        if (currentSession === s && s.active.get() && routeTrusted) {
                            while (playQueue.isNotEmpty() &&
                                playQueueBytes + payload.size > maxPlayBytes
                            ) {
                                val evicted = playQueue.pollFirst() ?: break
                                playQueueBytes = (playQueueBytes - evicted.second.size).coerceAtLeast(0)
                            }
                            playQueue.addLast(playGen to payload)
                            playQueueBytes += payload.size
                            playLock.notifyAll()
                        }
                    }
                }
                result.success(null)
            }

            "setMuted" -> {
                val isMuted = call.argument<Boolean>("muted") ?: false
                synchronized(micLock) {
                    muted.set(isMuted)
                    micEpoch++
                    micQueue.clear()
                    if (isMuted) {
                        awaitingUnmuteFlush = false
                    } else {
                        // Rebuild AudioRecord on capture thread so stale buffered audio can never leak on unmute.
                        awaitingUnmuteFlush = true
                        unmuteTargetEpoch = micEpoch
                    }
                }
                result.success(null)
            }

            "setRoute" -> {
                val requested = call.argument<String>("route") ?: "earpiece"
                val (route, err) = applyRoute(requested)
                if (route != null) {
                    result.success(route)
                } else {
                    result.error("ROUTE_FAILED", err ?: "音频路由切换失败", null)
                }
            }

            "getCurrentRoute" -> {
                result.success(detectCurrentRoute())
            }

            "flushPlayback" -> {
                val flushed = flushPlaybackOnly()
                if (flushed) {
                    result.success(null)
                } else {
                    result.error("FLUSH_FAILED", "音频缓冲清空失败，已暂停下行", null)
                }
            }

            "closeSession" -> {
                closeSessionInternal()
                setKeepScreenOn(false)
                result.success(null)
            }

            else -> result.notImplemented()
        }
    }

    private fun handleBrowserCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method != "openUrl") {
            result.notImplemented()
            return
        }
        val raw = call.argument<String>("url")?.trim().orEmpty()
        val uri = try {
            Uri.parse(raw)
        } catch (_: Throwable) {
            result.success(false)
            return
        }
        val scheme = uri.scheme?.lowercase().orEmpty()
        if ((scheme != "http" && scheme != "https") || uri.host.isNullOrBlank()) {
            result.success(false)
            return
        }
        try {
            val intent = Intent(Intent.ACTION_VIEW, uri).apply {
                addCategory(Intent.CATEGORY_BROWSABLE)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            activity.startActivity(intent)
            result.success(true)
        } catch (_: Throwable) {
            result.success(false)
        }
    }

    private fun hasMicPermission(): Boolean =
        ContextCompat.checkSelfPermission(
            activity,
            Manifest.permission.RECORD_AUDIO
        ) == PackageManager.PERMISSION_GRANTED

    internal fun mainExecutor() = ContextCompat.getMainExecutor(activity)

    private fun drainMicInternal(maxBytes: Int): ByteArray {
        val s = currentSession ?: return ByteArray(0)
        if (!s.active.get() || maxBytes <= 0) return ByteArray(0)
        val cap = minOf(maxBytes, (sampleRateHz / 5) * 2)
        val out = ByteArrayOutputStream(cap)
        synchronized(micLock) {
            if (!s.active.get() || muted.get() || awaitingUnmuteFlush) return ByteArray(0)
            while (micQueue.isNotEmpty() && out.size() < cap) {
                val next = micQueue.peekFirst() ?: break
                if (out.size() + next.size > cap) break
                micQueue.pollFirst()
                out.write(next)
            }
        }
        return out.toByteArray()
    }

    private fun flushPlaybackOnly(): Boolean {
        val s = currentSession
        var ok = true
        synchronized(playLock) {
            playGen++
            playQueue.clear()
            playQueueBytes = 0
            val trackRef = if (s != null) {
                synchronized(s.releaseLock) {
                    if (s.active.get() && !s.playReleased) s.currentTrack else null
                }
            } else {
                null
            }
            if (trackRef != null) {
                try {
                    trackRef.pause()
                    trackRef.flush()
                    if (s != null && s.active.get() && routeTrusted) {
                        trackRef.play()
                    }
                } catch (_: Throwable) {
                    routeTrusted = false
                    expectedRoute = null
                    ok = false
                }
            }
            playLock.notifyAll()
        }
        return ok
    }
}
