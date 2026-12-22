package io.u30air.u30air_app

import android.media.AudioAttributes
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.AudioRouting
import android.media.AudioTrack
import android.os.Build
import io.u30air.u30air_app.VoiceAudioBridge.SessionHandle

internal fun VoiceAudioBridge.mapDeviceType(type: Int): String = when (type) {
    AudioDeviceInfo.TYPE_BUILTIN_SPEAKER -> "speaker"
    AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
    AudioDeviceInfo.TYPE_BLE_HEADSET,
    AudioDeviceInfo.TYPE_BLUETOOTH_A2DP -> "bluetooth"
    AudioDeviceInfo.TYPE_BUILTIN_EARPIECE,
    AudioDeviceInfo.TYPE_WIRED_HEADSET,
    AudioDeviceInfo.TYPE_WIRED_HEADPHONES,
    AudioDeviceInfo.TYPE_USB_HEADSET -> "earpiece"
    else -> "unknown"
}

@Suppress("DEPRECATION")
internal fun VoiceAudioBridge.requestVoiceAudioFocus(): Boolean {
    val attrs = AudioAttributes.Builder()
        .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
        .build()
    var listenerRef: AudioManager.OnAudioFocusChangeListener? = null
    val listener = AudioManager.OnAudioFocusChangeListener { change ->
        if (focusChangeListener !== listenerRef) return@OnAudioFocusChangeListener
        if (change != AudioManager.AUDIOFOCUS_LOSS &&
            change != AudioManager.AUDIOFOCUS_LOSS_TRANSIENT
        ) {
            return@OnAudioFocusChangeListener
        }
        val session = currentSession ?: return@OnAudioFocusChangeListener
        failSessionAndStopPlayback(
            session,
            "系统来电或其他应用占用了音频，手机语音已中断"
        )
    }
    listenerRef = listener
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
        val req = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
            .setAudioAttributes(attrs)
            .setWillPauseWhenDucked(false)
            .setOnAudioFocusChangeListener(listener, mainHandler)
            .build()
        val status = audioManager.requestAudioFocus(req)
        if (status == AudioManager.AUDIOFOCUS_REQUEST_GRANTED) {
            focusRequest = req
            focusChangeListener = listener
            hasAudioFocus = true
        } else {
            focusRequest = null
            focusChangeListener = null
            hasAudioFocus = false
        }
    } else {
        val status = audioManager.requestAudioFocus(
            listener,
            AudioManager.STREAM_VOICE_CALL,
            AudioManager.AUDIOFOCUS_GAIN_TRANSIENT
        )
        if (status == AudioManager.AUDIOFOCUS_REQUEST_GRANTED) {
            focusChangeListener = listener
            hasAudioFocus = true
        } else {
            focusChangeListener = null
            hasAudioFocus = false
        }
    }
    return hasAudioFocus
}

@Suppress("DEPRECATION")
internal fun VoiceAudioBridge.abandonVoiceAudioFocus() {
    if (!hasAudioFocus && focusRequest == null && focusChangeListener == null) return
    try {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            focusRequest?.let { audioManager.abandonAudioFocusRequest(it) }
        } else if (hasAudioFocus) {
            audioManager.abandonAudioFocus(focusChangeListener)
        }
    } catch (_: Throwable) {
    } finally {
        focusRequest = null
        focusChangeListener = null
        hasAudioFocus = false
    }
}

internal fun VoiceAudioBridge.notifyRouteChanged(
    route: String,
    paused: Boolean,
    session: SessionHandle,
    expectedPlayGen: Long,
    verifyLiveRoute: Boolean = false
) {
    mainHandler.post {
        val emitRoute = synchronized(playLock) {
            val valid = currentSession === session &&
                session.active.get() &&
                playGen == expectedPlayGen &&
                routeTrusted == !paused
            if (!valid) {
                null
            } else if (paused) {
                detectCurrentRoute()
            } else if (!verifyLiveRoute || detectCurrentRoute() == route) {
                route
            } else {
                null
            }
        } ?: return@post
        audioChannel?.invokeMethod(
            "onRouteChanged",
            mapOf("route" to emitRoute, "paused" to paused)
        )
    }
}

internal fun VoiceAudioBridge.onSystemRouteChanged() {
    val session = currentSession ?: return
    var actual = "unknown"
    var pausedOut = false
    var notifyPlayGen = 0L
    synchronized(playLock) {
        if (!session.active.get()) return
        actual = detectCurrentRoute()
        val exp = expectedRoute
        if (actual == "unknown" || (exp != null && actual != exp)) {
            routeTrusted = false
            expectedRoute = null
            playGen++
            playQueue.clear()
            playQueueBytes = 0
            val trackRef = synchronized(session.releaseLock) {
                if (session.active.get() && !session.playReleased) session.currentTrack else null
            }
            try {
                trackRef?.pause()
                trackRef?.flush()
            } catch (_: Throwable) {
            }
            playLock.notifyAll()
        }
        pausedOut = !routeTrusted
        notifyPlayGen = playGen
    }
    notifyRouteChanged(actual, pausedOut, session, notifyPlayGen, verifyLiveRoute = true)
}

internal fun VoiceAudioBridge.registerRouteListeners(track: AudioTrack) {
    val devCb = object : AudioDeviceCallback() {
        override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>?) {
            onSystemRouteChanged()
        }

        override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>?) {
            onSystemRouteChanged()
        }
    }
    try {
        audioManager.registerAudioDeviceCallback(devCb, mainHandler)
        deviceCallback = devCb
    } catch (_: Throwable) {
        deviceCallback = null
    }

    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
        val rListener = AudioRouting.OnRoutingChangedListener {
            onSystemRouteChanged()
        }
        try {
            track.addOnRoutingChangedListener(rListener, mainHandler)
            routingListener = rListener
            routingListenerTrack = track
        } catch (_: Throwable) {
            routingListener = null
            routingListenerTrack = null
        }
    }

    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
        val cListener = AudioManager.OnCommunicationDeviceChangedListener {
            onSystemRouteChanged()
        }
        try {
            audioManager.addOnCommunicationDeviceChangedListener(
                mainExecutor(),
                cListener
            )
            commDeviceListener = cListener
        } catch (_: Throwable) {
            commDeviceListener = null
        }
    }
}

internal fun VoiceAudioBridge.unregisterRouteListeners() {
    deviceCallback?.let { cb ->
        try {
            audioManager.unregisterAudioDeviceCallback(cb)
        } catch (_: Throwable) {
        }
    }
    deviceCallback = null

    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
        val listener = routingListener
        val track = routingListenerTrack
        if (listener != null && track != null) {
            try {
                track.removeOnRoutingChangedListener(listener)
            } catch (_: Throwable) {
            }
        }
    }
    routingListener = null
    routingListenerTrack = null

    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
        val listener = commDeviceListener as? AudioManager.OnCommunicationDeviceChangedListener
        if (listener != null) {
            try {
                audioManager.removeOnCommunicationDeviceChangedListener(listener)
            } catch (_: Throwable) {
            }
        }
    }
    commDeviceListener = null
}

internal fun VoiceAudioBridge.detectCurrentRoute(): String {
    val track = currentSession?.let { s ->
        synchronized(s.releaseLock) {
            if (!s.playReleased) s.currentTrack else null
        }
    }
    val routed = try {
        track?.routedDevice
    } catch (_: Throwable) {
        null
    }
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
        val comm = try {
            audioManager.communicationDevice
        } catch (_: Throwable) {
            null
        }
        // API 31+ requires both routedDevice and communicationDevice to exist and agree.
        if (routed == null || comm == null) {
            return "unknown"
        }
        val routedKind = mapDeviceType(routed.type)
        val commKind = mapDeviceType(comm.type)
        return if (routedKind == commKind) routedKind else "unknown"
    }
    // On API 23-30, never treat device availability as proof of active AudioTrack routing.
    return if (routed != null) mapDeviceType(routed.type) else "unknown"
}

@Suppress("DEPRECATION")
internal fun VoiceAudioBridge.applyRoute(requested: String): Pair<String?, String?> {
    val want = when (requested) {
        "speaker", "bluetooth", "earpiece", "default" -> requested
        else -> return null to "不支持的音频路由：$requested"
    }
    val session = currentSession
    val opPlayGen = synchronized(playLock) {
        routeTrusted = false
        expectedRoute = null
        playGen++
        playQueue.clear()
        playQueueBytes = 0
        val trackRef = session?.let { s ->
            synchronized(s.releaseLock) {
                if (s.active.get() && !s.playReleased) s.currentTrack else null
            }
        }
        try {
            trackRef?.pause()
            trackRef?.flush()
        } catch (_: Throwable) {
        }
        playLock.notifyAll()
        playGen
    }

    fun confirmActualRoute(): Pair<String?, String?> {
        if (session == null || !session.active.get()) {
            return null to "语音会话已关闭，无法确认路由"
        }
        val silence = ByteArray((sampleRateHz / 50) * 2)
        var lastActual = "unknown"
        var aborted = false
        for (attempt in 0 until VoiceAudioBridge.ROUTE_CONFIRM_ATTEMPTS) {
            val confirmed = synchronized(playLock) {
                if (!session.active.get() || playGen != opPlayGen) {
                    aborted = true
                    false
                } else {
                    val trackRef = synchronized(session.releaseLock) {
                        if (session.active.get() && !session.playReleased) session.currentTrack else null
                    }
                    if (trackRef == null) {
                        aborted = true
                        false
                    } else {
                        // Prime AudioTrack with silence while routeTrusted stays false so business PCM remains blocked.
                        try {
                            if (attempt == 0) {
                                trackRef.play()
                            }
                            trackRef.write(
                                silence,
                                0,
                                silence.size,
                                AudioTrack.WRITE_NON_BLOCKING
                            )
                        } catch (_: Throwable) {
                        }
                        lastActual = detectCurrentRoute()
                        if (lastActual != "unknown" && (want == "default" || lastActual == want)
                            && session.active.get() && playGen == opPlayGen) {
                            expectedRoute = lastActual
                            routeTrusted = true
                            playLock.notifyAll()
                            true
                        } else {
                            false
                        }
                    }
                }
            }
            if (confirmed) {
                return lastActual to null
            }
            if (aborted) {
                break
            }
            if (attempt + 1 < VoiceAudioBridge.ROUTE_CONFIRM_ATTEMPTS) {
                try {
                    Thread.sleep(VoiceAudioBridge.ROUTE_CONFIRM_DELAY_MS)
                } catch (_: InterruptedException) {
                    break
                }
            }
        }
        var failPlayGen = 0L
        var shouldNotifyFail = false
        synchronized(playLock) {
            if (playGen == opPlayGen) {
                playGen++
                failPlayGen = playGen
                shouldNotifyFail = true
                routeTrusted = false
                expectedRoute = null
                playQueue.clear()
                playQueueBytes = 0
                val trackRef = synchronized(session.releaseLock) {
                    if (session.active.get() && !session.playReleased) session.currentTrack else null
                }
                try {
                    trackRef?.pause()
                    trackRef?.flush()
                } catch (_: Throwable) {
                }
                playLock.notifyAll()
            }
        }
        if (shouldNotifyFail) {
            notifyRouteChanged(lastActual, true, session, failPlayGen)
        }
        return when (want) {
            "default" -> null to "无法确认系统当前音频输出"
            "earpiece" -> null to "无法确认已切回听筒（当前路由：$lastActual）"
            "bluetooth" -> null to "蓝牙音频设备未就绪（当前路由：$lastActual）"
            else -> null to "未能切换到免提输出（当前路由：$lastActual）"
        }
    }

    if (want == "default") {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                audioManager.clearCommunicationDevice()
            } else {
                audioManager.stopBluetoothSco()
                audioManager.isBluetoothScoOn = false
                audioManager.isSpeakerphoneOn = false
            }
        } catch (_: Throwable) {
            session?.let { notifyRouteChanged(detectCurrentRoute(), true, it, opPlayGen) }
            return null to "无法恢复系统音频输出"
        }
        return confirmActualRoute()
    }

    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
        val devices = try {
            audioManager.availableCommunicationDevices
        } catch (_: Throwable) {
            emptyList()
        }
        val targetDevice = when (want) {
            "speaker" -> devices.firstOrNull {
                it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER
            }
            "bluetooth" -> devices.firstOrNull {
                it.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
                    it.type == AudioDeviceInfo.TYPE_BLE_HEADSET
            }
            else -> devices.firstOrNull {
                it.type == AudioDeviceInfo.TYPE_BUILTIN_EARPIECE ||
                    it.type == AudioDeviceInfo.TYPE_WIRED_HEADSET ||
                    it.type == AudioDeviceInfo.TYPE_WIRED_HEADPHONES ||
                    it.type == AudioDeviceInfo.TYPE_USB_HEADSET
            }
        }
        if (targetDevice != null) {
            val ok = try {
                audioManager.setCommunicationDevice(targetDevice)
            } catch (_: Throwable) {
                false
            }
            if (ok) {
                return confirmActualRoute()
            }
        }
        if (want == "earpiece") {
            try {
                audioManager.clearCommunicationDevice()
            } catch (_: Throwable) {
            }
            return confirmActualRoute()
        }
        if (session != null) {
            notifyRouteChanged(detectCurrentRoute(), true, session, opPlayGen)
        }
        if (want == "bluetooth") {
            return null to "未检测到可用的蓝牙通话设备"
        }
        return null to "无法切换到免提输出"
    }

    return try {
        when (want) {
            "speaker" -> {
                audioManager.stopBluetoothSco()
                audioManager.isBluetoothScoOn = false
                audioManager.isSpeakerphoneOn = true
                confirmActualRoute()
            }
            "bluetooth" -> {
                val hasBt = audioManager.getDevices(AudioManager.GET_DEVICES_OUTPUTS).any {
                    it.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
                        it.type == AudioDeviceInfo.TYPE_BLE_HEADSET
                }
                if (!hasBt) {
                    if (session != null) {
                        notifyRouteChanged(detectCurrentRoute(), true, session, opPlayGen)
                    }
                    null to "未检测到可用的蓝牙通话设备"
                } else {
                    audioManager.isSpeakerphoneOn = false
                    audioManager.startBluetoothSco()
                    audioManager.isBluetoothScoOn = true
                    confirmActualRoute()
                }
            }
            else -> {
                audioManager.stopBluetoothSco()
                audioManager.isBluetoothScoOn = false
                audioManager.isSpeakerphoneOn = false
                confirmActualRoute()
            }
        }
    } catch (e: Throwable) {
        if (session != null) {
            notifyRouteChanged(detectCurrentRoute(), true, session, opPlayGen)
        }
        null to (e.message ?: "音频路由切换失败")
    }
}
