import AVFoundation

/// VAD-based audio recorder with silence detection, dead-input recovery, and continuous mode.
/// Uses AVAudioEngine + isVoiceProcessingEnabled for hardware noise suppression and AEC.
///
/// Two ways to hand off an utterance:
/// - **File** (default): record from speech onset until `silenceTimeoutMs`
///   of quiet, then deliver the WAV via `onRecordingComplete`.
/// - **Streaming** (`streamingMode`): speech onset opens a stream — the
///   last second of audio first, so the opening word isn't lost to the
///   attack debounce — and 16 kHz PCM flows out via `onStreamEvent`
///   until the server says the turn is over (`streamEnded`). Local
///   silence doesn't end the turn; the server's end-of-turn model does.
actor AudioRecorderService {
    enum State: Sendable, Equatable {
        case idle, listening, recording, processing
    }

    enum StreamEvent: Sendable {
        case start(id: Int, sampleRate: Int)
        case audio(Data)
        case stop(id: Int, reason: String)
    }

    // MARK: - Public state

    private(set) var state: State = .idle

    // MARK: - Configuration

    var silenceThresholdDb: Float = -35
    var silenceTimeoutMs: Int = 1500
    var minDurationMs: Int = 400
    var attackDebounceMs: Int = 300
    var earpieceMode: Bool = false

    // MARK: - Callbacks

    var onRecordingComplete: (@Sendable (String, String, URL) async -> Void)?
    var onStateChange: (@Sendable (State) async -> Void)?
    var onMeteringUpdate: (@Sendable (Float) async -> Void)?
    /// Streaming mode output. Synchronous and order-preserving: the
    /// receiver queues events for sending.
    var onStreamEvent: (@Sendable (StreamEvent) -> Void)?

    // MARK: - Streaming STT

    /// Set by `startListening(streaming:)`; fixed for the listening session.
    private(set) var streamingMode = false
    /// Backstop if the server never ends a turn: this much local silence
    /// with a stream open stops it.
    private var streamSilenceCapMs = 5000
    static let streamSampleRate = 16000
    private let streamChunkBytes = 2560          // 80 ms, Flux's recommended frame
    private let preRollBytes = 32000             // 1 s
    private let maxStreamDuration: Duration = .seconds(120)
    private let streamFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: Double(streamSampleRate), channels: 1, interleaved: true,
    )!
    private var streamConverter: AVAudioConverter?
    private var preRoll = Data()
    private var pendingStreamBytes = Data()
    private var openStreamId: Int?
    private var nextStreamId = 1
    private var streamStart: ContinuousClock.Instant?

    // MARK: - Metering

    private(set) var currentMeteringLevel: Float = -160

    // MARK: - Internal state

    private var engine: AVAudioEngine?
    private var audioFile: AVAudioFile?
    private var audioFileURL: URL?
    private var tapFormat: AVAudioFormat?
    private var meteringTask: Task<Void, Never>?
    private var interruptionObserver: NSObjectProtocol?
    private var isActive = false
    private var isStopping = false
    private var speechDetected = false
    private var silenceStart: ContinuousClock.Instant?
    private var recordStart: ContinuousClock.Instant?
    private var attackStart: ContinuousClock.Instant?
    private var preferredInput: AVAudioSessionPortDescription?
    private var meteringTick = 0
    private var deadInputTicks = 0
    private var engineStoppedTicks = 0
    private var isContinuousRestart = false
    // Tap buffers reach the actor through one ordered stream — a Task per
    // buffer can run out of order, which garbles streamed audio.
    private var tapFeed: AsyncStream<[Float]>.Continuation?
    private var tapConsumer: Task<Void, Never>?

    private let deadInputThreshold: Float = -100
    private let deadInputTickLimit = 5
    private let engineStoppedTickLimit = 3

    // MARK: - Public API

    func startListening(streaming: Bool = false, streamSilenceCapMs: Int = 5000) async {
        streamingMode = streaming
        self.streamSilenceCapMs = streamSilenceCapMs
        print("[STT][lifecycle] startListening called (streaming=\(streaming), stopping=\(isStopping), active=\(isActive), state=\(state))")
        let priorState = state
        let priorActive = isActive
        Task { @MainActor in
            ActivityLog.shared.add("recording_start_requested", context: [
                "prior_state": String(describing: priorState),
                "prior_active": priorActive,
            ])
        }
        await cleanup()

        let granted: Bool
        if #available(iOS 17.0, *) {
            granted = await AVAudioApplication.requestRecordPermission()
        } else {
            granted = await withCheckedContinuation { cont in
                AVAudioSession.sharedInstance().requestRecordPermission { ok in
                    cont.resume(returning: ok)
                }
            }
        }

        guard granted else {
            print("[STT] Microphone permission denied")
            return
        }

        AudioSessionManager.deactivate()
        try? await Task.sleep(for: .milliseconds(100))

        do {
            try AudioSessionManager.configure(earpieceMode ? .earpiece : .playAndRecord)
        } catch {
            print("[STT] Failed to configure audio session: \(error)")
            return
        }

        isActive = true
        isStopping = false
        isContinuousRestart = true

        registerInterruptionObserver()
        print("[STT][lifecycle] startListening → startEngine")
        await startEngine()
    }

    func stopListening() async {
        print("[STT][lifecycle] stopListening called (speech=\(speechDetected), active=\(isActive), stopping=\(isStopping))")
        let hadSpeech = speechDetected
        let priorState = state
        Task { @MainActor in
            ActivityLog.shared.add("recording_stop_requested", context: [
                "had_speech": hadSpeech,
                "prior_state": String(describing: priorState),
            ])
        }
        isStopping = true
        isActive = false
        stopMeteringPoll()

        if streamingMode {
            endStreamLocally(reason: "stopped")
            await cleanup()
            return
        }

        if speechDetected {
            print("[STT][lifecycle] stopListening: has speech → processRecording")
            await processRecording()
        } else {
            print("[STT][lifecycle] stopListening: no speech → cleanup")
            await cleanup()
        }
    }

    /// No-op: AVAudioEngine + isVoiceProcessingEnabled handles AEC at the OS level.
    func discardAndRestartRecording() async {
        print("[STT][echo-flush] discardAndRestartRecording — no-op (AEC active)")
    }

    func setPreferredInput(_ port: AVAudioSessionPortDescription) {
        preferredInput = port
        try? AVAudioSession.sharedInstance().setPreferredInput(port)
    }

    func setMuted(_ muted: Bool) {
        if muted {
            if openStreamId != nil {
                endStreamLocally(reason: "muted")
                resetStreamTurn()
            }
            stopMeteringPoll()
            removeTap()
            currentMeteringLevel = -160
            Task { await onMeteringUpdate?(-160) }
            print("[STT] mic muted")
        } else {
            if let engine, let fmt = tapFormat {
                installTap(on: engine, format: fmt)
                startMeteringPoll()
            }
            print("[STT] mic unmuted")
        }
    }

    func getAvailableInputs() -> [AVAudioSessionPortDescription] {
        AVAudioSession.sharedInstance().availableInputs ?? []
    }

    func getCurrentInput() -> AVAudioSessionPortDescription? {
        AVAudioSession.sharedInstance().currentRoute.inputs.first
    }

    /// The server ended stream `id` (end of turn, error, or it had no
    /// such stream). `nil` ends whatever is open.
    func streamEnded(id: Int?) async {
        guard let open = openStreamId, id == nil || id == open else { return }
        print("[STT][stream] server ended stream \(open)")
        resetStreamTurn()
        await setState(.listening)
    }

    // MARK: - Private

    private func startEngine() async {
        print("[STT][lifecycle] startEngine (active=\(isActive), continuous=\(isContinuousRestart), stopping=\(isStopping))")
        guard isActive else {
            print("[STT][lifecycle] startEngine: bailing — not active")
            return
        }

        if openStreamId != nil {
            endStreamLocally(reason: "engine_restart")
        }
        resetStreamTurn()
        speechDetected = false
        silenceStart = nil
        attackStart = nil
        meteringTick = 0
        deadInputTicks = 0
        engineStoppedTicks = 0
        currentMeteringLevel = -160
        await setState(.listening)

        do {
            if !isContinuousRestart {
                try AudioSessionManager.configure(earpieceMode ? .earpiece : .playAndRecord)
            }
            isContinuousRestart = false

            if let preferred = preferredInput {
                try? AVAudioSession.sharedInstance().setPreferredInput(preferred)
            }

            let newEngine = AVAudioEngine()

            // Enable voice processing (NS + AEC) — must be called before prepare()
            try? newEngine.inputNode.setVoiceProcessingEnabled(true)

            newEngine.prepare()
            try newEngine.start()
            engine = newEngine

            // Request mono Float32 tap at the hardware sample rate.
            let nativeSampleRate = newEngine.inputNode.outputFormat(forBus: 0).sampleRate
            guard let monoFormat = AVAudioFormat(
                standardFormatWithSampleRate: nativeSampleRate, channels: 1
            ) else { throw NSError(domain: "AudioRecorder", code: -1, userInfo: nil) }
            tapFormat = monoFormat
            streamConverter = AVAudioConverter(from: monoFormat, to: streamFormat)

            // Prepare WAV output file (Int16 PCM, mono)
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("relay_recording_\(UUID().uuidString).wav")
            let wavSettings: [String: Any] = [
                AVFormatIDKey: Int(kAudioFormatLinearPCM),
                AVSampleRateKey: nativeSampleRate,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
            ]
            // commonFormat: .pcmFormatFloat32 — write(from:) accepts Float32 buffers,
            // AVAudioFile converts to Int16 PCM on disk automatically.
            audioFile = try AVAudioFile(
                forWriting: url,
                settings: wavSettings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            audioFileURL = url

            installTap(on: newEngine, format: monoFormat)
            print("[STT][lifecycle] engine started, tap installed (sr=\(nativeSampleRate)Hz mono)")

            await SilentKeepAlive.shared.start()
            startMeteringPoll()
        } catch {
            print("[STT] Failed to start engine: \(error)")
            await cleanup()
        }
    }

    private func installTap(on engine: AVAudioEngine, format: AVAudioFormat) {
        tapFeed?.finish()
        tapConsumer?.cancel()
        let (buffers, feed) = AsyncStream.makeStream(of: [Float].self)
        tapFeed = feed
        tapConsumer = Task { [weak self] in
            for await samples in buffers {
                await self?.handleTapData(samples: samples)
            }
        }
        engine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
            // Copy samples synchronously before crossing the concurrency boundary.
            // [Float] is Sendable; AVAudioPCMBuffer is not.
            let frameCount = Int(buffer.frameLength)
            var samples = [Float](repeating: 0, count: frameCount)
            if let src = buffer.floatChannelData?[0], frameCount > 0 {
                memcpy(&samples, src, frameCount * MemoryLayout<Float>.size)
            }
            feed.yield(samples)
        }
    }

    private func removeTap() {
        engine?.inputNode.removeTap(onBus: 0)
        tapFeed?.finish()
        tapFeed = nil
        tapConsumer?.cancel()
        tapConsumer = nil
    }

    private func handleTapData(samples: [Float]) async {
        guard isActive else { return }

        if streamingMode, let pcm = convertForStream(samples) {
            if openStreamId != nil {
                pendingStreamBytes.append(pcm)
                flushStreamChunks()
            } else {
                preRoll.append(pcm)
                if preRoll.count > preRollBytes {
                    preRoll = Data(preRoll.suffix(preRollBytes))
                }
            }
        }

        // Reconstruct buffer from copied samples and write to file
        if !streamingMode, let file = audioFile,
           let format = tapFormat,
           let writeBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(samples.count)) {
            writeBuffer.frameLength = UInt32(samples.count)
            if let dst = writeBuffer.floatChannelData?[0] {
                samples.withUnsafeBufferPointer { ptr in
                    if let base = ptr.baseAddress {
                        dst.assign(from: base, count: samples.count)
                    }
                }
            }
            try? file.write(from: writeBuffer)
        }

        // Compute RMS → dB
        var sumSquares: Float = 0
        for s in samples { sumSquares += s * s }
        let rms = samples.isEmpty ? 0 : sqrt(sumSquares / Float(samples.count))
        let db: Float = rms > 1e-9 ? 20 * log10(rms) : -160

        currentMeteringLevel = db
        await onMeteringUpdate?(db)

        // VAD state machine
        if db > silenceThresholdDb {
            silenceStart = nil
            if !speechDetected {
                let now = ContinuousClock.now
                if attackStart == nil { attackStart = now }
                if now - attackStart! >= .milliseconds(attackDebounceMs) {
                    print("[STT] speech detected (db=\(String(format: "%.1f", db)), sustained \(attackDebounceMs)ms)")
                    speechDetected = true
                    attackStart = nil
                    recordStart = .now
                    if streamingMode { openStream() }
                    await setState(.recording)
                }
            }
        } else {
            attackStart = nil
            if streamingMode {
                if openStreamId != nil {
                    if silenceStart == nil { silenceStart = .now }
                    if ContinuousClock.now - silenceStart! >= .milliseconds(streamSilenceCapMs) {
                        print("[STT][stream] no end of turn after \(streamSilenceCapMs)ms of silence — stopping")
                        endStreamLocally(reason: "local_silence")
                        resetStreamTurn()
                        await setState(.listening)
                    }
                }
            } else if speechDetected {
                if silenceStart == nil {
                    silenceStart = .now
                } else if ContinuousClock.now - silenceStart! >= .milliseconds(silenceTimeoutMs) {
                    print("[STT] silence timeout, processing recording")
                    await processRecording()
                }
            }
        }

        if streamingMode, let id = openStreamId, let start = streamStart,
           ContinuousClock.now - start >= maxStreamDuration {
            print("[STT][stream] \(id) hit the max duration — stopping")
            endStreamLocally(reason: "max_duration")
            resetStreamTurn()
            await setState(.listening)
        }
    }

    // MARK: - Streaming

    private func openStream() {
        let id = nextStreamId
        nextStreamId += 1
        openStreamId = id
        streamStart = .now
        print("[STT][stream] open \(id) (pre-roll \(preRoll.count / 32)ms)")
        onStreamEvent?(.start(id: id, sampleRate: Self.streamSampleRate))
        pendingStreamBytes = preRoll
        preRoll = Data()
        flushStreamChunks()
    }

    private func flushStreamChunks(all: Bool = false) {
        while pendingStreamBytes.count >= streamChunkBytes {
            onStreamEvent?(.audio(Data(pendingStreamBytes.prefix(streamChunkBytes))))
            pendingStreamBytes = Data(pendingStreamBytes.dropFirst(streamChunkBytes))
        }
        if all, !pendingStreamBytes.isEmpty {
            onStreamEvent?(.audio(pendingStreamBytes))
            pendingStreamBytes = Data()
        }
    }

    /// Send what's buffered and tell the server to finish the turn with
    /// what it has heard.
    private func endStreamLocally(reason: String) {
        guard let id = openStreamId else { return }
        flushStreamChunks(all: true)
        print("[STT][stream] stop \(id) (\(reason))")
        onStreamEvent?(.stop(id: id, reason: reason))
        openStreamId = nil
    }

    /// Back to waiting for speech. Pre-roll restarts empty so the next
    /// stream can't resend audio the last one already covered.
    private func resetStreamTurn() {
        openStreamId = nil
        streamStart = nil
        pendingStreamBytes = Data()
        preRoll = Data()
        speechDetected = false
        silenceStart = nil
        attackStart = nil
        recordStart = nil
    }

    /// Native-rate Float32 mono → 16 kHz Int16 mono.
    private func convertForStream(_ samples: [Float]) -> Data? {
        guard let converter = streamConverter, let inFormat = tapFormat, !samples.isEmpty,
              let input = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(samples.count)),
              let dst = input.floatChannelData?[0]
        else { return nil }
        input.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            if let base = src.baseAddress { dst.update(from: base, count: samples.count) }
        }
        let ratio = streamFormat.sampleRate / inFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(samples.count) * ratio) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: streamFormat, frameCapacity: capacity) else { return nil }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return input
        }
        guard status != .error, let channel = output.int16ChannelData, output.frameLength > 0 else {
            if let error { print("[STT][stream] convert failed: \(error)") }
            return nil
        }
        return Data(bytes: channel[0], count: Int(output.frameLength) * MemoryLayout<Int16>.size)
    }

    private func processRecording() async {
        let durationMs: Int
        if let start = recordStart {
            let d = ContinuousClock.now - start
            durationMs = Int(d.components.seconds * 1000) + Int(d.components.attoseconds / 1_000_000_000_000_000)
        } else {
            durationMs = 0
        }
        let hadSpeech = speechDetected
        print("[STT][lifecycle] processRecording (duration=\(durationMs)ms, stopping=\(isStopping), hadSpeech=\(hadSpeech))")

        if isStopping {
            // Full teardown — engine stops here
            stopMeteringPoll()
            removeTap()
            engine?.stop()
            engine = nil
            audioFile = nil
            let url = audioFileURL
            audioFileURL = nil

            if hadSpeech && durationMs >= minDurationMs, let url {
                await setState(.processing)
                await MainActor.run { HapticService.impact(.light) }
                do {
                    let data = try Data(contentsOf: url)
                    let base64 = data.base64EncodedString()
                    print("[STT][lifecycle] sending recording (\(durationMs)ms, \(base64.count) b64 chars)")
                    await onRecordingComplete?(base64, "wav", url)
                } catch {
                    print("[STT] Failed to read recording: \(error)")
                    try? FileManager.default.removeItem(at: url)
                }
            } else if let url {
                print("[STT] discarded: \(!hadSpeech ? "no speech" : "too short (\(durationMs)ms)")")
                try? FileManager.default.removeItem(at: url)
            }
            await cleanup()
            return
        }

        // Continuous mode: rotate the audio file, keep engine and tap running.
        // All file operations are synchronous (no await) so the tap sees a valid
        // audioFile the next time handleTapData runs on the actor.
        let oldURL = audioFileURL
        audioFile = nil        // flushes and closes the AVAudioFile on disk
        audioFileURL = nil
        openNewAudioFile()     // new file ready before any queued tap tasks run

        // Reset VAD state for the next utterance
        speechDetected = false
        silenceStart = nil
        attackStart = nil
        recordStart = nil
        await setState(.listening)

        guard let url = oldURL else { return }

        if !hadSpeech || durationMs < minDurationMs {
            print("[STT] discarded: \(!hadSpeech ? "no speech" : "too short (\(durationMs)ms)")")
            try? FileManager.default.removeItem(at: url)
            return
        }

        await setState(.processing)
        await MainActor.run { HapticService.impact(.light) }

        do {
            let data = try Data(contentsOf: url)
            let base64 = data.base64EncodedString()
            print("[STT][lifecycle] sending recording (\(durationMs)ms, \(base64.count) b64 chars)")
            await onRecordingComplete?(base64, "wav", url)
        } catch {
            print("[STT] Failed to read recording: \(error)")
            try? FileManager.default.removeItem(at: url)
        }

        await setState(.listening)
    }

    private func openNewAudioFile() {
        guard let tapFormat else { return }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("relay_recording_\(UUID().uuidString).wav")
        let wavSettings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: tapFormat.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        do {
            audioFile = try AVAudioFile(
                forWriting: url,
                settings: wavSettings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            audioFileURL = url
        } catch {
            print("[STT] Failed to open new audio file: \(error)")
        }
    }

    private func cleanup() async {
        print("[STT][lifecycle] cleanup (stopping=\(isStopping), active=\(isActive), state=\(state))")
        endStreamLocally(reason: "cleanup")
        resetStreamTurn()
        removeInterruptionObserver()
        isActive = false
        isStopping = false
        speechDetected = false
        silenceStart = nil
        attackStart = nil
        currentMeteringLevel = -160
        stopMeteringPoll()

        removeTap()
        engine?.stop()
        engine = nil
        audioFile = nil

        if let url = audioFileURL {
            try? FileManager.default.removeItem(at: url)
            audioFileURL = nil
        }

        if !earpieceMode {
            try? AudioSessionManager.configure(.playback)
        }

        await setState(.idle)
        print("[STT][lifecycle] cleanup done → idle")
    }

    private func startMeteringPoll() {
        stopMeteringPoll()
        meteringTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled else { break }
                await self?.handleHealthTick()
            }
        }
    }

    private func stopMeteringPoll() {
        meteringTask?.cancel()
        meteringTask = nil
    }

    // MARK: - Health check

    private func handleHealthTick() async {
        guard isActive else { return }
        meteringTick += 1

        guard let engine else {
            print("[STT][health] isActive=true but engine=nil")
            return
        }

        guard engine.isRunning else {
            engineStoppedTicks += 1
            if engineStoppedTicks >= engineStoppedTickLimit {
                print("[STT][recovery] engine stopped for \(engineStoppedTicks) ticks — recovering")
                engineStoppedTicks = 0
                stopMeteringPoll()
                removeTap()
                self.engine = nil
                audioFile = nil
                if let url = audioFileURL {
                    try? FileManager.default.removeItem(at: url)
                    audioFileURL = nil
                }
                do {
                    try AudioSessionManager.configure(earpieceMode ? .earpiece : .playAndRecord)
                } catch {
                    print("[STT][recovery] configure failed: \(error)")
                    return
                }
                isActive = true
                isContinuousRestart = true
                await startEngine()
            }
            return
        }
        engineStoppedTicks = 0

        if meteringTick % 20 == 0 {
            print("[STT][health] tick=\(meteringTick) db=\(String(format: "%.1f", currentMeteringLevel))dB speech=\(speechDetected)")
        }

        // Dead-input detection: currentMeteringLevel stuck far below threshold
        if !speechDetected, currentMeteringLevel <= deadInputThreshold {
            deadInputTicks += 1
            if deadInputTicks >= deadInputTickLimit {
                print("[STT][dead-input] stuck at \(String(format: "%.1f", currentMeteringLevel))dB — full reset")
                stopMeteringPoll()
                removeTap()
                engine.stop()
                self.engine = nil
                audioFile = nil
                if let url = audioFileURL {
                    try? FileManager.default.removeItem(at: url)
                    audioFileURL = nil
                }
                AudioSessionManager.deactivate()
                try? await Task.sleep(for: .milliseconds(100))
                do {
                    try AudioSessionManager.configure(earpieceMode ? .earpiece : .playAndRecord)
                } catch {
                    print("[STT][dead-input] Failed to reconfigure: \(error)")
                    isActive = false
                    await setState(.idle)
                    return
                }
                isActive = true
                isContinuousRestart = true
                await startEngine()
            }
        } else {
            deadInputTicks = 0
        }
    }

    // MARK: - Audio Session Interruption

    private func registerInterruptionObserver() {
        guard interruptionObserver == nil else { return }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] notification in
            guard let self else { return }
            let typeValue = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let optionsValue = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { await self.handleAudioInterruption(typeValue: typeValue, optionsValue: optionsValue) }
        }
    }

    private func removeInterruptionObserver() {
        if let obs = interruptionObserver {
            NotificationCenter.default.removeObserver(obs)
            interruptionObserver = nil
        }
    }

    private func handleAudioInterruption(typeValue: UInt?, optionsValue: UInt) async {
        guard let typeValue, let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }

        switch type {
        case .began:
            print("[STT][interruption] Audio session interrupted")
            stopMeteringPoll()
            removeTap()
            engine?.stop()
            engine = nil
            audioFile = nil
            if let url = audioFileURL {
                try? FileManager.default.removeItem(at: url)
                audioFileURL = nil
            }
            // Leave isActive=true so .ended handler restarts

        case .ended:
            let shouldResume = AVAudioSession.InterruptionOptions(rawValue: optionsValue).contains(.shouldResume)
            print("[STT][interruption] Interruption ended (shouldResume=\(shouldResume), isActive=\(isActive))")
            guard isActive else { return }

            AudioSessionManager.deactivate()
            try? await Task.sleep(for: .milliseconds(200))
            do {
                try AudioSessionManager.configure(earpieceMode ? .earpiece : .playAndRecord)
            } catch {
                print("[STT][interruption] Failed to reconfigure: \(error)")
                isActive = false
                await setState(.idle)
                return
            }
            isContinuousRestart = true
            await startEngine()

        @unknown default:
            break
        }
    }

    private func setState(_ newState: State) async {
        state = newState
        await onStateChange?(newState)
    }
}
