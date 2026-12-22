package io.u30air.u30air_app

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaPlayer
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

@Suppress("DEPRECATION")
internal class RecordingPlayerBridge(private val context: Context) {
    private val manager = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
    private val main = Handler(Looper.getMainLooper())
    private val attributes = AudioAttributes.Builder()
        .setUsage(AudioAttributes.USAGE_MEDIA)
        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
        .build()
    private var channel: MethodChannel? = null
    private var player: MediaPlayer? = null
    private var preparing: MethodChannel.Result? = null
    private var focus: AudioFocusRequest? = null
    private var focused = false
    private var listening = false

    private val noisy = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (intent.action == AudioManager.ACTION_AUDIO_BECOMING_NOISY) pauseForLoss()
        }
    }

    private val focusListener = AudioManager.OnAudioFocusChangeListener { change ->
        if (change < 0) pauseForLoss()
    }

    private fun pauseForLoss() {
        if (player == null) return
        if (preparing != null) {
            stop()
            return
        }
        try {
            pause()
            channel?.invokeMethod("onAudioBecomingNoisy", null)
        } catch (_: Exception) {
            fail()
        }
    }

    private val progress = object : Runnable {
        override fun run() {
            val active = player ?: return
            try {
                channel?.invokeMethod("onProgress", mapOf(
                    "positionMs" to active.currentPosition, "durationMs" to active.duration,
                    "playing" to active.isPlaying
                ))
                if (active.isPlaying) main.postDelayed(this, 250)
            } catch (_: Exception) {
                fail()
            }
        }
    }

    fun attach(engine: FlutterEngine) {
        channel = MethodChannel(engine.dartExecutor.binaryMessenger, "io.u30air/recording_player")
        channel?.setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "getCapabilities" -> result.success(mapOf("wav" to true, "amr" to true, "awb" to true))
                    "play" -> play(call.argument<String>("path").orEmpty(), result)
                    "pause" -> { pause(); result.success(null) }
                    "resume" -> {
                        val active = player
                        if (active == null || preparing != null || !start(active)) {
                            result.error("AUDIO_BUSY", "无法继续播放", null)
                        } else {
                            result.success(null)
                        }
                    }
                    "seek" -> {
                        val position = call.argument<Number>("positionMs")?.toInt() ?: 0
                        player?.seekTo(position.coerceAtLeast(0))
                        result.success(null)
                    }
                    "stop" -> { stop(); result.success(null) }
                    else -> result.notImplemented()
                }
            } catch (_: Exception) {
                if (preparing === result) {
                    fail()
                } else {
                    stop()
                    result.error("PLAYBACK_ERROR", "录音播放失败", null)
                }
            }
        }
    }

    private fun play(path: String, result: MethodChannel.Result) {
        stop()
        preparing = result
        val next = MediaPlayer()
        player = next
        next.setAudioAttributes(attributes)
        next.setOnPreparedListener { ready ->
            if (player !== ready || preparing !== result) return@setOnPreparedListener
            try {
                val duration = ready.duration
                if (!start(ready)) {
                    preparing = null
                    stop()
                    result.error("AUDIO_BUSY", "无法取得音频焦点", null)
                    return@setOnPreparedListener
                }
                preparing = null
                result.success(duration)
            } catch (_: Exception) {
                fail()
            }
        }
        next.setOnErrorListener { failed, _, _ ->
            if (player === failed) fail()
            true
        }
        next.setOnCompletionListener { completed ->
            if (player === completed) {
                stop()
                channel?.invokeMethod("onCompleted", null)
            }
        }
        next.setDataSource(path)
        next.prepareAsync()
    }

    private fun start(active: MediaPlayer): Boolean {
        if (!focused) {
            val status = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val req = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
                    .setAudioAttributes(attributes)
                    .setWillPauseWhenDucked(true)
                    .setOnAudioFocusChangeListener(focusListener, main)
                    .build()
                focus = req
                manager.requestAudioFocus(req)
            } else {
                manager.requestAudioFocus(focusListener, AudioManager.STREAM_MUSIC,
                    AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
            }
            focused = status == AudioManager.AUDIOFOCUS_REQUEST_GRANTED
            if (!focused) return false
        }
        if (!listening) {
            val filter = IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY)
            if (Build.VERSION.SDK_INT >= 33) {
                context.registerReceiver(noisy, filter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                context.registerReceiver(noisy, filter)
            }
            listening = true
        }
        active.start()
        main.removeCallbacks(progress)
        main.postDelayed(progress, 250)
        return true
    }

    private fun abandonFocus() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            focus?.let { runCatching { manager.abandonAudioFocusRequest(it) } }
        } else if (focused) {
            runCatching { manager.abandonAudioFocus(focusListener) }
        }
        focus = null
        focused = false
    }

    private fun pause() {
        main.removeCallbacks(progress)
        if (player?.isPlaying == true) player?.pause()
        abandonFocus()
    }

    private fun fail() {
        val pending = preparing
        preparing = null
        stop()
        if (pending != null) {
            pending.error("UNSUPPORTED_FORMAT", "无法解码录音", null)
        } else {
            channel?.invokeMethod("onError", mapOf("code" to "PLAYBACK_ERROR"))
        }
    }

    private fun stop() {
        main.removeCallbacks(progress)
        val old = player
        player = null
        runCatching { old?.release() }
        if (listening) runCatching { context.unregisterReceiver(noisy) }
        listening = false
        abandonFocus()
        preparing?.error("CANCELLED", "播放已取消", null)
        preparing = null
    }

    fun dispose() {
        stop()
        channel?.setMethodCallHandler(null)
        channel = null
    }
}
