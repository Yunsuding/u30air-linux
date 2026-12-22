package io.u30air.u30air_app

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaRecorder
import android.media.audiofx.AcousticEchoCanceler
import android.media.audiofx.AudioEffect
import android.media.audiofx.NoiseSuppressor
import android.os.Build
import io.u30air.u30air_app.VoiceAudioBridge.SessionHandle

internal fun VoiceAudioBridge.releaseCaptureResources(
    aecRef: AcousticEchoCanceler?,
    nsRef: NoiseSuppressor?,
    recRef: AudioRecord?
) {
    try {
        aecRef?.release()
    } catch (_: Throwable) {
    }
    try {
        nsRef?.release()
    } catch (_: Throwable) {
    }
    try {
        recRef?.stop()
    } catch (_: Throwable) {
    }
    try {
        recRef?.release()
    } catch (_: Throwable) {
    }
}

internal fun VoiceAudioBridge.releasePlayResources(trackRef: AudioTrack?) {
    try {
        trackRef?.pause()
        trackRef?.flush()
        trackRef?.stop()
    } catch (_: Throwable) {
    }
    try {
        trackRef?.release()
    } catch (_: Throwable) {
    }
}

internal fun VoiceAudioBridge.createCapturePipeline(
    rate: Int,
    recBufSize: Int
): Triple<AudioRecord, AcousticEchoCanceler?, NoiseSuppressor?> {
    val recorder = AudioRecord(
        MediaRecorder.AudioSource.VOICE_COMMUNICATION,
        rate,
        AudioFormat.CHANNEL_IN_MONO,
        AudioFormat.ENCODING_PCM_16BIT,
        recBufSize
    )
    if (recorder.state != AudioRecord.STATE_INITIALIZED) {
        recorder.release()
        throw IllegalStateException("AudioRecord 初始化失败")
    }

    var aecLocal: AcousticEchoCanceler? = null
    try {
        if (AcousticEchoCanceler.isAvailable()) {
            val created = AcousticEchoCanceler.create(recorder.audioSessionId)
            if (created != null) {
                val rc = try {
                    created.setEnabled(true)
                } catch (_: Throwable) {
                    AudioEffect.ERROR
                }
                if (rc == AudioEffect.SUCCESS) {
                    aecLocal = created
                } else {
                    try {
                        created.release()
                    } catch (_: Throwable) {
                    }
                }
            }
        }
    } catch (_: Throwable) {
        aecLocal = null
    }

    var nsLocal: NoiseSuppressor? = null
    try {
        if (NoiseSuppressor.isAvailable()) {
            val created = NoiseSuppressor.create(recorder.audioSessionId)
            if (created != null) {
                val rc = try {
                    created.setEnabled(true)
                } catch (_: Throwable) {
                    AudioEffect.ERROR
                }
                if (rc == AudioEffect.SUCCESS) {
                    nsLocal = created
                } else {
                    try {
                        created.release()
                    } catch (_: Throwable) {
                    }
                }
            }
        }
    } catch (_: Throwable) {
        nsLocal = null
    }

    return Triple(recorder, aecLocal, nsLocal)
}

internal fun VoiceAudioBridge.failSessionAndStopPlayback(session: SessionHandle, msg: String) {
    var failedNow = false
    synchronized(playLock) {
        if (!session.active.get()) return
        session.errorMessage = msg
        lastIoError = msg
        routeTrusted = false
        expectedRoute = null
        playGen++
        playQueue.clear()
        playQueueBytes = 0
        val trackRef = synchronized(session.releaseLock) {
            if (!session.playReleased) session.currentTrack else null
        }
        try {
            trackRef?.pause()
            trackRef?.flush()
        } catch (_: Throwable) {
        }
        session.active.set(false)
        failedNow = true
        playLock.notifyAll()
    }
    if (failedNow) {
        setKeepScreenOn(false, onlyIfInactiveSession = session)
    }
}

internal fun VoiceAudioBridge.pauseAndFlushPlayback(session: SessionHandle) {
    synchronized(playLock) {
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
}

internal fun VoiceAudioBridge.openSessionInternal(rate: Int) {
    closeSessionInternal()
    lastIoError = null
    sampleRateHz = rate
    val frameBytes = (rate / 50) * 2
    val minRecBuf = AudioRecord.getMinBufferSize(
        rate,
        AudioFormat.CHANNEL_IN_MONO,
        AudioFormat.ENCODING_PCM_16BIT
    ).coerceAtLeast(frameBytes * 4)
    val recBufSize = maxOf(minRecBuf, frameBytes * 8)

    val minPlayBuf = AudioTrack.getMinBufferSize(
        rate,
        AudioFormat.CHANNEL_OUT_MONO,
        AudioFormat.ENCODING_PCM_16BIT
    ).coerceAtLeast(frameBytes * 4)
    val playBufSize = maxOf(minPlayBuf, frameBytes * 8)

    if (!requestVoiceAudioFocus()) {
        throw IllegalStateException("未能获取系统语音焦点，请关闭其他占用音频的应用后重试")
    }
    audioManager.mode = AudioManager.MODE_IN_COMMUNICATION
    modeChangedToComm = true

    val (initialRec, initialAec, initialNs) = createCapturePipeline(rate, recBufSize)
    val track = try {
        AudioTrack.Builder()
            .setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                    .build()
            )
            .setAudioFormat(
                AudioFormat.Builder()
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                    .setSampleRate(rate)
                    .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                    .build()
            )
            .setBufferSizeInBytes(playBufSize)
            .setTransferMode(AudioTrack.MODE_STREAM)
            .build()
    } catch (e: Throwable) {
        releaseCaptureResources(initialAec, initialNs, initialRec)
        throw e
    }
    if (track.state != AudioTrack.STATE_INITIALIZED) {
        track.release()
        releaseCaptureResources(initialAec, initialNs, initialRec)
        throw IllegalStateException("AudioTrack 初始化失败")
    }

    val session = SessionHandle(++sessionSeq).also { s ->
        s.currentRecorder = initialRec
        s.currentAec = initialAec
        s.currentNs = initialNs
        s.currentTrack = track
    }
    synchronized(micLock) {
        muted.set(false)
        micEpoch++
        awaitingUnmuteFlush = false
        unmuteTargetEpoch = micEpoch
        micQueue.clear()
    }
    synchronized(playLock) {
        playGen++
        playQueue.clear()
        playQueueBytes = 0
    }
    expectedRoute = null
    routeTrusted = false
    currentSession = session
    registerRouteListeners(track)

    initialRec.startRecording()
    track.play()

    captureThread = Thread({
        val chunk = ByteArray(frameBytes)
        var zeroReads = 0
        var activeRecorder = initialRec
        try {
            while (session.active.get()) {
                val rebuildRequest = synchronized(micLock) {
                    if (awaitingUnmuteFlush) unmuteTargetEpoch else null
                }
                if (rebuildRequest != null) {
                    val oldTuple = synchronized(session.releaseLock) {
                        if (!session.active.get() || session.captureReleased) {
                            null
                        } else {
                            val prev = Triple(
                                session.currentRecorder,
                                session.currentAec,
                                session.currentNs
                            )
                            session.currentRecorder = null
                            session.currentAec = null
                            session.currentNs = null
                            prev
                        }
                    } ?: break
                    releaseCaptureResources(oldTuple.second, oldTuple.third, oldTuple.first)
                    if (!session.active.get()) break

                    var created: Triple<AudioRecord, AcousticEchoCanceler?, NoiseSuppressor?>? = null
                    val newTuple = try {
                        val pipeline = createCapturePipeline(rate, recBufSize)
                        created = pipeline
                        pipeline.first.startRecording()
                        pipeline
                    } catch (e: Throwable) {
                        created?.let { releaseCaptureResources(it.second, it.third, it.first) }
                        failSessionAndStopPlayback(
                            session,
                            "AudioRecord rebuild failed: ${e.message ?: e.javaClass.simpleName}"
                        )
                        break
                    }
                    val installed = synchronized(session.releaseLock) {
                        if (!session.active.get() || session.captureReleased) {
                            false
                        } else {
                            session.currentRecorder = newTuple.first
                            session.currentAec = newTuple.second
                            session.currentNs = newTuple.third
                            true
                        }
                    }
                    if (!installed) {
                        releaseCaptureResources(newTuple.second, newTuple.third, newTuple.first)
                        break
                    }
                    activeRecorder = newTuple.first
                    zeroReads = 0
                    synchronized(micLock) {
                        if (session.active.get() && !muted.get() && micEpoch == rebuildRequest) {
                            awaitingUnmuteFlush = false
                        }
                    }
                    continue
                }

                val readEpoch = synchronized(micLock) { micEpoch }
                var offset = 0
                while (offset < frameBytes && session.active.get()) {
                    val n = try {
                        activeRecorder.read(chunk, offset, frameBytes - offset)
                    } catch (e: Throwable) {
                        failSessionAndStopPlayback(
                            session,
                            "AudioRecord read exception: ${e.message ?: e.javaClass.simpleName}"
                        )
                        break
                    }
                    if (n < 0) {
                        failSessionAndStopPlayback(session, "AudioRecord read failed ($n)")
                        break
                    }
                    if (n == 0) {
                        zeroReads++
                        if (zeroReads >= VoiceAudioBridge.MAX_ZERO_READS) {
                            failSessionAndStopPlayback(
                                session,
                                "AudioRecord returned empty data repeatedly"
                            )
                            break
                        }
                        try {
                            Thread.sleep(5)
                        } catch (_: InterruptedException) {
                            break
                        }
                        continue
                    }
                    zeroReads = 0
                    offset += n
                }
                if (!session.active.get()) break
                if (offset <= 0) continue
                val evenLen = offset - (offset % 2)
                if (evenLen <= 0) continue
                val copy = chunk.copyOf(evenLen)
                synchronized(micLock) {
                    if (session.active.get() &&
                        !muted.get() &&
                        !awaitingUnmuteFlush &&
                        readEpoch == micEpoch
                    ) {
                        while (micQueue.size >= VoiceAudioBridge.MAX_MIC_FRAMES) {
                            micQueue.pollFirst()
                        }
                        micQueue.addLast(copy)
                    }
                }
            }
        } finally {
            val toRelease = synchronized(session.releaseLock) {
                session.captureExited = true
                if (session.stopUnblocked.get() && !session.captureReleased) {
                    session.captureReleased = true
                    val triple = Triple(
                        session.currentRecorder,
                        session.currentAec,
                        session.currentNs
                    )
                    session.currentRecorder = null
                    session.currentAec = null
                    session.currentNs = null
                    triple
                } else {
                    null
                }
            }
            if (toRelease != null) {
                releaseCaptureResources(toRelease.second, toRelease.third, toRelease.first)
            }
        }
    }, "u30-voice-capture-${session.id}").apply {
        isDaemon = true
        start()
    }

    playbackThread = Thread({
        try {
            while (session.active.get()) {
                val entry = synchronized(playLock) {
                    while ((playQueue.isEmpty() || !routeTrusted) && session.active.get()) {
                        try {
                            playLock.wait(100)
                        } catch (_: InterruptedException) {
                            break
                        }
                    }
                    if (!routeTrusted || !session.active.get()) {
                        null
                    } else {
                        val next = playQueue.pollFirst()
                        if (next != null) {
                            playQueueBytes = (playQueueBytes - next.second.size).coerceAtLeast(0)
                        }
                        next
                    }
                }
                if (entry == null || !session.active.get()) continue
                val (framePlayGen, frame) = entry
                var off = 0
                var zeroWrites = 0
                while (off < frame.size && session.active.get()) {
                    var abortedForRoute: String? = null
                    var abortedPlayGen = 0L
                    var abortedForGen = false
                    var writeErr: String? = null
                    val written = synchronized(playLock) {
                        if (!session.active.get() || !routeTrusted || framePlayGen != playGen) {
                            abortedForGen = true
                            0
                        } else {
                            val liveRoute = detectCurrentRoute()
                            val exp = expectedRoute
                            if (liveRoute == "unknown" || exp == null || liveRoute != exp) {
                                routeTrusted = false
                                expectedRoute = null
                                playGen++
                                abortedPlayGen = playGen
                                playQueue.clear()
                                playQueueBytes = 0
                                try {
                                    track.pause()
                                    track.flush()
                                } catch (_: Throwable) {
                                }
                                playLock.notifyAll()
                                abortedForRoute = liveRoute
                                0
                            } else {
                                try {
                                    // Non-blocking write serialized under playLock prevents stale PCM after route switch.
                                    track.write(
                                        frame,
                                        off,
                                        frame.size - off,
                                        AudioTrack.WRITE_NON_BLOCKING
                                    )
                                } catch (e: Throwable) {
                                    writeErr = "AudioTrack write exception: ${e.message ?: e.javaClass.simpleName}"
                                    0
                                }
                            }
                        }
                    }
                    if (abortedForRoute != null) {
                        notifyRouteChanged(abortedForRoute!!, true, session, abortedPlayGen)
                        break
                    }
                    if (abortedForGen) break
                    if (writeErr != null) {
                        failSessionAndStopPlayback(session, writeErr)
                        break
                    }
                    if (written < 0) {
                        failSessionAndStopPlayback(session, "AudioTrack write failed ($written)")
                        break
                    }
                    if (written == 0) {
                        zeroWrites++
                        if (zeroWrites >= VoiceAudioBridge.MAX_ZERO_WRITES) {
                            failSessionAndStopPlayback(session, "AudioTrack stalled repeatedly")
                            break
                        }
                        try {
                            Thread.sleep(5)
                        } catch (_: InterruptedException) {
                            break
                        }
                        continue
                    }
                    zeroWrites = 0
                    off += written
                }
            }
        } finally {
            val trackToRelease = synchronized(session.releaseLock) {
                session.playExited = true
                if (session.stopUnblocked.get() && !session.playReleased) {
                    session.playReleased = true
                    val tr = session.currentTrack
                    session.currentTrack = null
                    tr
                } else {
                    null
                }
            }
            if (trackToRelease != null) {
                releasePlayResources(trackToRelease)
            }
        }
    }, "u30-voice-play-${session.id}").apply {
        isDaemon = true
        start()
    }
}

@Suppress("DEPRECATION")
internal fun VoiceAudioBridge.closeSessionInternal() {
    val session = currentSession
    currentSession = null
    // Atomically deactivate, untrust route, bump playGen, and pause/flush/stop track under playLock.
    // Preserves strict playLock -> releaseLock ordering so playbackThread can never see exp == null while trusted.
    val rec = synchronized(playLock) {
        session?.active?.set(false)
        routeTrusted = false
        expectedRoute = null
        playGen++
        playQueue.clear()
        playQueueBytes = 0
        val pair = if (session != null) {
            synchronized(session.releaseLock) {
                session.currentRecorder to session.currentTrack
            }
        } else {
            null to null
        }
        try {
            pair.second?.pause()
            pair.second?.flush()
            pair.second?.stop()
        } catch (_: Throwable) {
        }
        playLock.notifyAll()
        pair.first
    }
    unregisterRouteListeners()

    synchronized(micLock) {
        micEpoch++
        awaitingUnmuteFlush = false
        micQueue.clear()
        muted.set(false)
    }

    // Unblock & stop native capture I/O BEFORE setting stopUnblocked so workers cannot release early.
    try {
        rec?.stop()
    } catch (_: Throwable) {
    }
    session?.stopUnblocked?.set(true)

    val capThread = captureThread
    captureThread = null
    if (capThread != null) {
        capThread.interrupt()
        try {
            capThread.join(100)
        } catch (_: InterruptedException) {
        }
    }
    val pThread = playbackThread
    playbackThread = null
    if (pThread != null) {
        pThread.interrupt()
        try {
            pThread.join(100)
        } catch (_: InterruptedException) {
        }
    }

    if (session != null) {
        val relCap = synchronized(session.releaseLock) {
            if ((capThread == null || session.captureExited) && !session.captureReleased) {
                session.captureReleased = true
                val triple = Triple(
                    session.currentRecorder,
                    session.currentAec,
                    session.currentNs
                )
                session.currentRecorder = null
                session.currentAec = null
                session.currentNs = null
                triple
            } else {
                null
            }
        }
        if (relCap != null) {
            releaseCaptureResources(relCap.second, relCap.third, relCap.first)
        }
        val relPlay = synchronized(session.releaseLock) {
            if ((pThread == null || session.playExited) && !session.playReleased) {
                session.playReleased = true
                val trackRef = session.currentTrack
                session.currentTrack = null
                trackRef
            } else {
                null
            }
        }
        if (relPlay != null) {
            releasePlayResources(relPlay)
        }
    }

    // Only restore audio mode when this bridge actually acquired MODE_IN_COMMUNICATION.
    if (modeChangedToComm) {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                audioManager.clearCommunicationDevice()
            } else {
                audioManager.stopBluetoothSco()
                audioManager.isBluetoothScoOn = false
                audioManager.isSpeakerphoneOn = false
            }
        } catch (_: Throwable) {
        }
        try {
            audioManager.mode = AudioManager.MODE_NORMAL
        } catch (_: Throwable) {
        }
        modeChangedToComm = false
    }
    abandonVoiceAudioFocus()
    lastIoError = null
}
