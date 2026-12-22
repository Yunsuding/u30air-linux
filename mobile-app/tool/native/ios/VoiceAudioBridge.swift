import AVFoundation
import Darwin
import Flutter
import UIKit

/// Native iOS VoWiFi audio & external browser bridge.
/// Automatically registered in `AppDelegate.swift` by `tool/patch_platforms.py --ios`.
final class VoiceAudioBridge {
    static let shared = VoiceAudioBridge()

    private let audioChannelName = "io.u30air/voice_audio"
    private let browserChannelName = "io.u30air/external_browser"
    private let shareChannelName = "io.u30air/file_share"
    private let deepLinkChannelName = "io.u30air/deep_link"
    private let maxMicFrames = 8
    private let maxPlayBacklogMs = 400
    private let maxDownlinkBytes = 20480
    private let maxConsecutiveConvertFailures = 10

    private let queue = DispatchQueue(label: "io.u30air.voice_audio")
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var playFormat: AVAudioFormat?
    private var sampleRateHz: Int = 8000
    private var micFrames: [Data] = []
    private var micRemainder = Data()
    private var queuedPlaySamples: Int = 0
    private var sessionGen: UInt64 = 0
    private var playGen: UInt64 = 0
    private var captureEpoch: UInt64 = 0
    private var unmuteAfterSec: Double = 0
    private var consecutiveConvertFailures: Int = 0
    private var lastIoError: String?
    private var expectedRoute: String?
    private var expectedOutputUid: String?
    private var routeTrusted = false
    private var routeObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?
    private var muted = false
    private var running = false
    private var audioChannel: FlutterMethodChannel?
    private var browserChannel: FlutterMethodChannel?
    private var shareChannel: FlutterMethodChannel?
    private var deepLinkChannel: FlutterMethodChannel?
    private var pendingInitialUrl: String?
    private let recordingBridge = RecordingPlayerBridge()

    private init() {}

    func attach(controller: FlutterViewController) {
        recordingBridge.attach(controller: controller)
        let audioCh = FlutterMethodChannel(
            name: audioChannelName,
            binaryMessenger: controller.binaryMessenger
        )
        audioCh.setMethodCallHandler { [weak self] call, result in
            self?.handleAudio(call, result: result)
        }
        audioChannel = audioCh

        let browserCh = FlutterMethodChannel(
            name: browserChannelName,
            binaryMessenger: controller.binaryMessenger
        )
        browserCh.setMethodCallHandler { call, result in
            guard call.method == "openUrl",
                  let args = call.arguments as? [String: Any],
                  let raw = args["url"] as? String,
                  let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let scheme = url.scheme?.lowercased(),
                  (scheme == "https" || scheme == "http"),
                  let host = url.host, !host.isEmpty else {
                result(false)
                return
            }
            DispatchQueue.main.async {
                UIApplication.shared.open(url, options: [:]) { ok in
                    result(ok)
                }
            }
        }
        browserChannel = browserCh

        let shareCh = FlutterMethodChannel(
            name: shareChannelName,
            binaryMessenger: controller.binaryMessenger
        )
        shareCh.setMethodCallHandler { [weak controller] call, result in
            guard call.method == "shareFile",
                  let args = call.arguments as? [String: Any],
                  let rawPath = args["path"] as? String else {
                result(false)
                return
            }
            let targetUrl = URL(fileURLWithPath: rawPath).resolvingSymlinksInPath()
            let fm = FileManager.default
            var allowedRoots: [String] = []
            if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
                allowedRoots.append(docs.appendingPathComponent("u30air_call_recs").resolvingSymlinksInPath().path + "/")
            }
            allowedRoots.append(URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("u30air_call_recs").resolvingSymlinksInPath().path + "/")
            let insideAllowed = allowedRoots.contains { targetUrl.path.hasPrefix($0) }
            guard insideAllowed,
                  fm.fileExists(atPath: targetUrl.path),
                  targetUrl.pathExtension.lowercased() == "wav" else {
                result(FlutterError(code: "INVALID_PATH", message: "录音文件路径不安全或不存在", details: nil))
                return
            }
            DispatchQueue.main.async {
                guard let presenter = controller else {
                    result(false)
                    return
                }
                let activity = UIActivityViewController(activityItems: [targetUrl], applicationActivities: nil)
                if let pop = activity.popoverPresentationController {
                    pop.sourceView = presenter.view
                    pop.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 1, height: 1)
                    pop.permittedArrowDirections = []
                }
                presenter.present(activity, animated: true) {
                    result(true)
                }
            }
        }
        shareChannel = shareCh

        let linkCh = FlutterMethodChannel(
            name: deepLinkChannelName,
            binaryMessenger: controller.binaryMessenger
        )
        linkCh.setMethodCallHandler { [weak self] call, result in
            guard call.method == "getInitialLink" else {
                result(FlutterMethodNotImplemented)
                return
            }
            let url = self?.pendingInitialUrl
            self?.pendingInitialUrl = nil
            result(url)
        }
        deepLinkChannel = linkCh
    }

    func handleIncomingUrl(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "u30air" else { return false }
        let raw = url.absoluteString
        if let ch = deepLinkChannel {
            DispatchQueue.main.async {
                ch.invokeMethod("onLink", arguments: raw)
            }
        } else {
            pendingInitialUrl = raw
        }
        return true
    }

    private func handleAudio(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "ensureMicPermission":
            let session = AVAudioSession.sharedInstance()
            switch session.recordPermission {
            case .granted:
                result(true)
            case .denied:
                result(false)
            case .undetermined:
                session.requestRecordPermission { granted in
                    DispatchQueue.main.async { result(granted) }
                }
            @unknown default:
                result(false)
            }

        case "openSession":
            guard let args = call.arguments as? [String: Any],
                  let rate = args["sampleRateHz"] as? Int,
                  rate == 8000 || rate == 16000 else {
                result(FlutterError(code: "BAD_RATE", message: "仅支持 8000 或 16000 Hz", details: nil))
                return
            }
            guard AVAudioSession.sharedInstance().recordPermission == .granted else {
                result(FlutterError(code: "NO_PERMISSION", message: "未授予麦克风权限", details: nil))
                return
            }
            do {
                try openSession(rate: rate)
                // Auto-lock would background the app and drop the voice session.
                setIdleTimerDisabled(true)
                result(nil)
            } catch {
                closeSession()
                result(FlutterError(code: "OPEN_FAILED", message: error.localizedDescription, details: nil))
            }

        case "drainMicPcm":
            let ioErr = queue.sync { () -> String? in
                (!running && lastIoError != nil) ? lastIoError : nil
            }
            if let err = ioErr {
                result(FlutterError(code: "AUDIO_IO_FAILED", message: err, details: nil))
                return
            }
            let args = call.arguments as? [String: Any]
            let maxBytes = min(max(args?["maxBytes"] as? Int ?? 5120, 0), 5120)
            let data = drainMic(maxBytes: maxBytes)
            result(FlutterStandardTypedData(bytes: data))

        case "playDownlinkPcm":
            let ioErr = queue.sync { () -> String? in
                (!running && lastIoError != nil) ? lastIoError : nil
            }
            if let err = ioErr {
                result(FlutterError(code: "AUDIO_IO_FAILED", message: err, details: nil))
                return
            }
            if let args = call.arguments as? [String: Any],
               let typed = args["pcm"] as? FlutterStandardTypedData,
               typed.data.count > 0,
               typed.data.count % 2 == 0,
               typed.data.count <= maxDownlinkBytes {
                playDownlink(typed.data)
            }
            result(nil)

        case "setMuted":
            let args = call.arguments as? [String: Any]
            let next = args?["muted"] as? Bool ?? false
            queue.sync {
                muted = next
                captureEpoch &+= 1
                micFrames.removeAll()
                micRemainder.removeAll(keepingCapacity: false)
                if !next {
                    unmuteAfterSec = AVAudioTime.seconds(forHostTime: mach_absolute_time())
                }
            }
            result(nil)

        case "setRoute":
            let args = call.arguments as? [String: Any]
            let requested = args?["route"] as? String ?? "earpiece"
            do {
                let effective = try applyRoute(requested)
                result(effective)
            } catch {
                result(FlutterError(code: "ROUTE_FAILED", message: error.localizedDescription, details: nil))
            }

        case "getCurrentRoute":
            result(detectCurrentRoute(AVAudioSession.sharedInstance()))

        case "flushPlayback":
            queue.sync {
                playGen &+= 1
                queuedPlaySamples = 0
                player?.stop()
                if running && routeTrusted {
                    player?.play()
                }
            }
            result(nil)

        case "closeSession":
            closeSession()
            result(nil)

        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private func openSession(rate: Int) throws {
        closeSession()
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(
            .playAndRecord,
            mode: .voiceChat,
            options: [.allowBluetooth]
        )
        try session.setPreferredSampleRate(Double(rate))
        try session.setPreferredIOBufferDuration(0.02)
        try session.setActive(true)

        let audioEngine = AVAudioEngine()
        let playerNode = AVAudioPlayerNode()
        // Use standard Float32 non-interleaved format for AVAudioEngine.mainMixerNode compatibility.
        guard let mixerFormat = AVAudioFormat(
            standardFormatWithSampleRate: Double(rate),
            channels: 1
        ) else {
            throw NSError(domain: "io.u30air.voice", code: -1, userInfo: [NSLocalizedDescriptionKey: "无法创建播放 PCM 格式"])
        }
        guard let captureFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Double(rate),
            channels: 1,
            interleaved: true
        ) else {
            throw NSError(domain: "io.u30air.voice", code: -2, userInfo: [NSLocalizedDescriptionKey: "无法创建采集 PCM 格式"])
        }

        audioEngine.attach(playerNode)
        audioEngine.connect(playerNode, to: audioEngine.mainMixerNode, format: mixerFormat)

        let inputNode = audioEngine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0,
              let converter = AVAudioConverter(from: hwFormat, to: captureFormat) else {
            throw NSError(domain: "io.u30air.voice", code: -3, userInfo: [NSLocalizedDescriptionKey: "无法创建采样率转换器"])
        }

        let (activeGen, initialEpoch) = queue.sync { () -> (UInt64, UInt64) in
            sessionGen &+= 1
            playGen &+= 1
            captureEpoch &+= 1
            unmuteAfterSec = 0
            consecutiveConvertFailures = 0
            lastIoError = nil
            expectedRoute = nil
            expectedOutputUid = nil
            routeTrusted = false
            self.engine = audioEngine
            self.player = playerNode
            self.playFormat = mixerFormat
            self.sampleRateHz = rate
            self.micFrames.removeAll()
            self.micRemainder.removeAll(keepingCapacity: false)
            self.queuedPlaySamples = 0
            self.muted = false
            self.running = true
            return (sessionGen, captureEpoch)
        }
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session,
            queue: nil
        ) { [weak self] note in
            self?.handleRouteChange(note)
        }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: nil
        ) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
            self?.failSession(activeGen: activeGen, message: "系统来电或其他应用占用了音频，手机语音已中断")
        }

        let frameSamples = AVAudioFrameCount(rate / 50)
        let chunkBytes = Int(frameSamples) * 2
        let maxRemainderBytes = chunkBytes * (maxMicFrames + 1)
        var lastResetEpoch: UInt64 = initialEpoch

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] buffer, when in
            guard let self = self else { return }
            let state = self.queue.sync { () -> (UInt64, Double)? in
                guard self.running, self.sessionGen == activeGen, !self.muted else {
                    return nil
                }
                return (self.captureEpoch, self.unmuteAfterSec)
            }
            guard let (expectedEpoch, minSec) = state else { return }

            if expectedEpoch != lastResetEpoch {
                converter.reset()
                lastResetEpoch = expectedEpoch
            }
            if minSec > 0 {
                guard when.isHostTimeValid else { return }
                let bufStartSec = AVAudioTime.seconds(forHostTime: when.hostTime)
                if bufStartSec < minSec {
                    return
                }
            }

            let ratio = Double(rate) / max(hwFormat.sampleRate, 1.0)
            let estFrames = Int(ceil(Double(buffer.frameLength) * ratio)) + Int(frameSamples) + 64
            let capacity = AVAudioFrameCount(max(estFrames, Int(frameSamples) * 2))
            guard let converted = AVAudioPCMBuffer(pcmFormat: captureFormat, frameCapacity: capacity) else {
                self.recordConvertFailure(activeGen: activeGen)
                return
            }
            var error: NSError?
            var consumed = false
            let status = converter.convert(to: converted, error: &error) { _, outStatus in
                if consumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                outStatus.pointee = .haveData
                return buffer
            }
            guard error == nil,
                  (status == .haveData || status == .inputRanDry),
                  converted.frameLength > 0,
                  let ptr = converted.int16ChannelData?[0] else {
                self.recordConvertFailure(activeGen: activeGen)
                return
            }
            let raw = Data(bytes: ptr, count: Int(converted.frameLength) * 2)
            self.queue.sync {
                guard self.running,
                      self.sessionGen == activeGen,
                      !self.muted,
                      self.captureEpoch == expectedEpoch else {
                    return
                }
                self.consecutiveConvertFailures = 0
                self.micRemainder.append(raw)
                if self.micRemainder.count > maxRemainderBytes {
                    let dropCount = self.micRemainder.count - maxRemainderBytes
                    let alignedDrop = dropCount - (dropCount % 2)
                    if alignedDrop > 0 {
                        self.micRemainder.removeFirst(alignedDrop)
                    }
                }
                while self.micRemainder.count >= chunkBytes {
                    let chunk = Data(self.micRemainder.prefix(chunkBytes))
                    self.micRemainder.removeFirst(chunkBytes)
                    while self.micFrames.count >= self.maxMicFrames {
                        self.micFrames.removeFirst()
                    }
                    self.micFrames.append(chunk)
                }
            }
        }

        audioEngine.prepare()
        try audioEngine.start()
        // Wait for applyRoute() to confirm a trusted output route before starting playerNode.
    }

    private func setIdleTimerDisabled(_ disabled: Bool, onlyIfInactiveGen: UInt64? = nil) {
        let apply = { [weak self] in
            if let gen = onlyIfInactiveGen {
                guard let self = self else { return }
                let ok = self.queue.sync { !self.running && self.sessionGen == gen }
                guard ok else { return }
            } else if !disabled {
                if let self = self {
                    let active = self.queue.sync { self.running }
                    if active { return }
                }
            }
            UIApplication.shared.isIdleTimerDisabled = disabled
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    /// Stops I/O and lets the next Dart drain/play call surface the error and disconnect.
    private func failSession(activeGen: UInt64, message: String) {
        var failedNow = false
        queue.sync {
            guard running, sessionGen == activeGen else { return }
            lastIoError = message
            routeTrusted = false
            expectedRoute = nil
            expectedOutputUid = nil
            playGen &+= 1
            queuedPlaySamples = 0
            player?.stop()
            running = false
            failedNow = true
        }
        if failedNow {
            setIdleTimerDisabled(false, onlyIfInactiveGen: activeGen)
        }
    }

    private func recordConvertFailure(activeGen: UInt64) {
        var failedNow = false
        queue.sync {
            guard running, sessionGen == activeGen, !muted else { return }
            consecutiveConvertFailures += 1
            if consecutiveConvertFailures >= maxConsecutiveConvertFailures {
                lastIoError = "iOS 音频采集转换连续失败"
                routeTrusted = false
                expectedRoute = nil
                expectedOutputUid = nil
                playGen &+= 1
                queuedPlaySamples = 0
                player?.stop()
                running = false
                failedNow = true
            }
        }
        if failedNow {
            setIdleTimerDisabled(false, onlyIfInactiveGen: activeGen)
        }
    }

    private func drainMic(maxBytes: Int) -> Data {
        return queue.sync {
            guard running, !muted, maxBytes > 0 else { return Data() }
            let cap = min(maxBytes, (sampleRateHz / 5) * 2)
            var out = Data()
            while let first = micFrames.first, out.count + first.count <= cap {
                out.append(first)
                micFrames.removeFirst()
            }
            return out
        }
    }

    private func playDownlink(_ data: Data) {
        let totalSamples = data.count / 2
        let snapshot = queue.sync { () -> (UInt64, UInt64, AVAudioFormat, Int)? in
            guard running,
                  routeTrusted,
                  player != nil,
                  let format = self.playFormat else {
                return nil
            }
            let maxPlaySamples = (sampleRateHz * maxPlayBacklogMs) / 1000
            let avail = max(0, maxPlaySamples - queuedPlaySamples)
            guard avail > 0 else { return nil }
            let keepSamples = min(totalSamples, avail)
            return (sessionGen, playGen, format, keepSamples)
        }
        guard let (activeGen, activePlayGen, format, keepSamples) = snapshot else { return }
        let keepBytes = keepSamples * 2
        let slice = keepBytes < data.count ? data.suffix(keepBytes) : data
        let frameCount = AVAudioFrameCount(keepSamples)
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
              let dst = buf.floatChannelData?[0] else {
            return
        }
        buf.frameLength = frameCount
        slice.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            for i in 0..<keepSamples {
                let lo = UInt16(ptr[i * 2])
                let hi = UInt16(ptr[i * 2 + 1]) << 8
                let sample = Int16(bitPattern: lo | hi)
                dst[i] = Float(sample) / 32768.0
            }
        }
        var abortedRoute: String? = nil
        var abortedPlayGen: UInt64 = 0
        queue.sync {
            guard running,
                  routeTrusted,
                  sessionGen == activeGen,
                  playGen == activePlayGen,
                  let player = self.player else {
                return
            }
            let liveDesc = detectCurrentRouteDescriptor(AVAudioSession.sharedInstance())
            guard let exp = expectedRoute,
                  let expUid = expectedOutputUid,
                  liveDesc.route != "unknown",
                  liveDesc.route == exp,
                  liveDesc.uid == expUid else {
                routeTrusted = false
                expectedRoute = nil
                expectedOutputUid = nil
                playGen &+= 1
                abortedPlayGen = playGen
                queuedPlaySamples = 0
                player.stop()
                abortedRoute = liveDesc.route
                return
            }
            let maxPlaySamples = (sampleRateHz * maxPlayBacklogMs) / 1000
            let avail = max(0, maxPlaySamples - queuedPlaySamples)
            guard avail >= keepSamples else { return }
            queuedPlaySamples += keepSamples
            player.scheduleBuffer(buf) { [weak self] in
                self?.queue.async {
                    guard let self = self,
                          self.sessionGen == activeGen,
                          self.playGen == activePlayGen else {
                        return
                    }
                    self.queuedPlaySamples = max(0, self.queuedPlaySamples - keepSamples)
                }
            }
        }
        if abortedRoute != nil {
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                let emitRoute = self.queue.sync { () -> String? in
                    guard self.running,
                          self.sessionGen == activeGen,
                          self.playGen == abortedPlayGen,
                          !self.routeTrusted else {
                        return nil
                    }
                    return self.detectCurrentRoute(AVAudioSession.sharedInstance())
                }
                guard let finalRoute = emitRoute else { return }
                self.audioChannel?.invokeMethod(
                    "onRouteChanged",
                    arguments: ["route": finalRoute, "paused": true]
                )
            }
        }
    }

    private func handleRouteChange(_ notification: Notification) {
        let reasonRaw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
        let reason = reasonRaw.flatMap { AVAudioSession.RouteChangeReason(rawValue: $0) }
        var actual = "unknown"
        var actualUid: String? = nil
        var pausedOut = false
        var shouldNotify = false
        var notifySessionGen: UInt64 = 0
        var notifyPlayGen: UInt64 = 0
        queue.sync {
            guard running else { return }
            let desc = detectCurrentRouteDescriptor(AVAudioSession.sharedInstance())
            actual = desc.route
            actualUid = desc.uid
            shouldNotify = true
            let shouldInvalidate = (desc.route == "unknown") ||
                (desc.uid == nil) ||
                (expectedRoute != nil && (desc.route != expectedRoute || desc.uid != expectedOutputUid)) ||
                (expectedRoute == nil && reason == .oldDeviceUnavailable) ||
                (routeTrusted && (expectedRoute == nil || expectedOutputUid == nil))
            if shouldInvalidate {
                routeTrusted = false
                expectedRoute = nil
                expectedOutputUid = nil
                playGen &+= 1
                queuedPlaySamples = 0
                player?.stop()
            }
            pausedOut = !routeTrusted
            notifySessionGen = sessionGen
            notifyPlayGen = playGen
        }
        if shouldNotify {
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                let emitRoute = self.queue.sync { () -> String? in
                    guard self.running,
                          self.sessionGen == notifySessionGen,
                          self.playGen == notifyPlayGen,
                          self.routeTrusted == !pausedOut else {
                        return nil
                    }
                    let currentDesc = self.detectCurrentRouteDescriptor(AVAudioSession.sharedInstance())
                    if pausedOut {
                        return currentDesc.route
                    }
                    return (currentDesc.route == actual && currentDesc.uid == actualUid) ? currentDesc.route : nil
                }
                guard let finalRoute = emitRoute else { return }
                self.audioChannel?.invokeMethod(
                    "onRouteChanged",
                    arguments: ["route": finalRoute, "paused": pausedOut]
                )
            }
        }
    }

    private func classifyOutputPort(_ portType: AVAudioSession.Port) -> String? {
        switch portType {
        case .builtInSpeaker:
            return "speaker"
        case .bluetoothHFP, .bluetoothLE, .bluetoothA2DP:
            return "bluetooth"
        case .builtInReceiver, .headphones, .headsetMic:
            return "earpiece"
        default:
            return nil
        }
    }

    private func detectCurrentRouteDescriptor(_ session: AVAudioSession) -> (route: String, uid: String?) {
        let outputs = session.currentRoute.outputs
        guard outputs.count == 1, let only = outputs.first else {
            return ("unknown", nil)
        }
        guard let kind = classifyOutputPort(only.portType) else {
            return ("unknown", nil)
        }
        let uid = only.uid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !uid.isEmpty else {
            return ("unknown", nil)
        }
        return (kind, uid)
    }

    private func detectCurrentRoute(_ session: AVAudioSession) -> String {
        return detectCurrentRouteDescriptor(session).route
    }

    private func applyRoute(_ requested: String) throws -> String {
        let session = AVAudioSession.sharedInstance()
        let (activeGen, opPlayGen) = queue.sync { () -> (UInt64, UInt64) in
            routeTrusted = false
            expectedRoute = nil
            expectedOutputUid = nil
            playGen &+= 1
            queuedPlaySamples = 0
            player?.stop()
            return (sessionGen, playGen)
        }

        func finishConfirm(_ wanted: String, errorCode: Int, errorPrefix: String) throws -> String {
            var actual = "unknown"
            var confirmed = false
            var failPlayGen: UInt64 = 0
            queue.sync {
                let desc = detectCurrentRouteDescriptor(session)
                actual = desc.route
                if running && sessionGen == activeGen && playGen == opPlayGen &&
                    desc.uid != nil && desc.route != "unknown" &&
                    (wanted == "default" || desc.route == wanted) {
                    expectedRoute = desc.route
                    expectedOutputUid = desc.uid
                    routeTrusted = true
                    player?.play()
                    confirmed = true
                } else {
                    if sessionGen == activeGen && playGen == opPlayGen {
                        playGen &+= 1
                    }
                    expectedRoute = nil
                    expectedOutputUid = nil
                    routeTrusted = false
                    queuedPlaySamples = 0
                    player?.stop()
                    failPlayGen = playGen
                }
            }
            if !confirmed {
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    let emitRoute = self.queue.sync { () -> String? in
                        guard self.running,
                              self.sessionGen == activeGen,
                              self.playGen == failPlayGen,
                              !self.routeTrusted else {
                            return nil
                        }
                        return self.detectCurrentRoute(AVAudioSession.sharedInstance())
                    }
                    guard let finalRoute = emitRoute else { return }
                    self.audioChannel?.invokeMethod(
                        "onRouteChanged",
                        arguments: ["route": finalRoute, "paused": true]
                    )
                }
                throw NSError(
                    domain: "io.u30air.voice",
                    code: errorCode,
                    userInfo: [NSLocalizedDescriptionKey: "\(errorPrefix)（当前路由：\(actual)）"]
                )
            }
            return actual
        }

        switch requested {
        case "default":
            try session.overrideOutputAudioPort(.none)
            try session.setPreferredInput(nil)
            return try finishConfirm("default", errorCode: -14, errorPrefix: "无法确认系统音频输出")
        case "speaker":
            try session.overrideOutputAudioPort(.speaker)
            return try finishConfirm("speaker", errorCode: -10, errorPrefix: "未能切换到免提输出")
        case "bluetooth":
            try session.overrideOutputAudioPort(.none)
            if let btInput = session.availableInputs?.first(where: {
                $0.portType == .bluetoothHFP || $0.portType == .bluetoothLE
            }) {
                try? session.setPreferredInput(btInput)
            }
            return try finishConfirm("bluetooth", errorCode: -11, errorPrefix: "未检测到可用的蓝牙通话设备")
        case "earpiece":
            try session.overrideOutputAudioPort(.none)
            return try finishConfirm("earpiece", errorCode: -12, errorPrefix: "无法确认已切回听筒")
        default:
            throw NSError(domain: "io.u30air.voice", code: -13, userInfo: [NSLocalizedDescriptionKey: "不支持的音频路由：\(requested)"])
        }
    }

    private func closeSession() {
        let observers = queue.sync { () -> [NSObjectProtocol] in
            let prev = [routeObserver, interruptionObserver].compactMap { $0 }
            routeObserver = nil
            interruptionObserver = nil
            return prev
        }
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        let old = queue.sync { () -> (AVAudioEngine?, AVAudioPlayerNode?) in
            let prev = (engine, player)
            sessionGen &+= 1
            playGen &+= 1
            captureEpoch &+= 1
            running = false
            muted = false
            routeTrusted = false
            expectedRoute = nil
            expectedOutputUid = nil
            unmuteAfterSec = 0
            consecutiveConvertFailures = 0
            lastIoError = nil
            queuedPlaySamples = 0
            micFrames.removeAll()
            micRemainder.removeAll(keepingCapacity: false)
            engine = nil
            player = nil
            playFormat = nil
            return prev
        }
        setIdleTimerDisabled(false)
        old.1?.stop()
        old.0?.inputNode.removeTap(onBus: 0)
        old.0?.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

private final class RecordingPlayerBridge: NSObject, AVAudioPlayerDelegate {
    private var channel: FlutterMethodChannel?
    private var player: AVAudioPlayer?
    private var timer: Timer?
    private var observer: NSObjectProtocol?
    private var ownsSession = false

    func attach(controller: FlutterViewController) {
        stop()
        channel?.setMethodCallHandler(nil)
        channel = FlutterMethodChannel(name: "io.u30air/recording_player",
                                       binaryMessenger: controller.binaryMessenger)
        channel?.setMethodCallHandler { [weak self] call, result in
            self?.handle(call, result: result)
        }
    }

    private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as? [String: Any]
        switch call.method {
        case "getCapabilities":
            result(["wav": true, "amr": false, "awb": false])
        case "play":
            stop()
            guard let path = args?["path"] as? String,
                  URL(fileURLWithPath: path).pathExtension.lowercased() == "wav" else {
                result(FlutterError(code: "UNSUPPORTED_FORMAT", message: "仅支持 WAV 录音", details: nil))
                return
            }
            let session = AVAudioSession.sharedInstance()
            do {
                try session.setCategory(.playback, mode: .spokenAudio)
                try session.setActive(true)
                ownsSession = true
            } catch {
                result(FlutterError(code: "AUDIO_BUSY", message: "无法启用音频会话", details: nil))
                return
            }
            do {
                let active = try AVAudioPlayer(contentsOf: URL(fileURLWithPath: path))
                player = active
                active.delegate = self
                observer = NotificationCenter.default.addObserver(
                    forName: AVAudioSession.routeChangeNotification, object: session, queue: .main
                ) { [weak self, weak active] note in
                    guard let self = self, let active = active, active === self.player,
                          let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                          AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return }
                    self.pause()
                    self.channel?.invokeMethod("onAudioBecomingNoisy", arguments: nil)
                }
                guard active.prepareToPlay(), start(active) else {
                    throw NSError(domain: "io.u30air.recording", code: -1)
                }
                result(Int(active.duration * 1000))
            } catch {
                stop()
                result(FlutterError(code: "UNSUPPORTED_FORMAT", message: "无法解码录音", details: nil))
            }
        case "pause":
            pause()
            result(nil)
        case "resume":
            guard let active = player, start(active) else {
                stop()
                result(FlutterError(code: "PLAYBACK_ERROR", message: "无法继续播放", details: nil))
                return
            }
            result(nil)
        case "seek":
            if let active = player, let ms = args?["positionMs"] as? NSNumber {
                active.currentTime = max(0, min(active.duration, ms.doubleValue / 1000))
            }
            result(nil)
        case "stop":
            stop()
            result(nil)
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private func start(_ active: AVAudioPlayer) -> Bool {
        guard active.play() else { return false }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self = self, let current = self.player else { return }
            self.channel?.invokeMethod("onProgress", arguments: [
                "positionMs": Int(current.currentTime * 1000),
                "durationMs": Int(current.duration * 1000),
                "playing": current.isPlaying
            ])
        }
        return true
    }

    private func pause() {
        timer?.invalidate()
        timer = nil
        player?.pause()
    }

    private func stop() {
        pause()
        player?.delegate = nil
        player?.stop()
        player = nil
        if let old = observer { NotificationCenter.default.removeObserver(old) }
        observer = nil
        if ownsSession {
            ownsSession = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        guard player === self.player else { return }
        stop()
        if flag {
            channel?.invokeMethod("onCompleted", arguments: nil)
        } else {
            channel?.invokeMethod("onError", arguments: ["code": "PLAYBACK_ERROR"])
        }
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        guard player === self.player else { return }
        stop()
        channel?.invokeMethod("onError", arguments: ["code": "UNSUPPORTED_FORMAT"])
    }
}
