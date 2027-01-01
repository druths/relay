import ActivityKit
import AVFoundation
import Foundation

@Observable
@MainActor
final class RelayViewModel {
    // MARK: - Published state

    var connected = false
    var activeSessionId: String?
    var activeAgentName: String?
    var activeSessionLabels: [String] = []
    var activeSpeaker = "operator"
    var status = "idle"
    var lobbyMessages: [Message] = []
    var sessionMessages: [Message] = []
    var agents: [Agent] = []
    var sessions: [Session] = []
    /// Every starred session, in the user's order. Loaded separately from
    /// `sessions` (which is paged by recency) so old favorites show up.
    var starredSessions: [Session] = []
    /// A session the user asked to open from outside the app (home-screen
    /// shortcut) that the server hasn't confirmed yet. Reconnect and
    /// resync open it in place of the previous session — the shortcut
    /// usually lands while the app is still coming back from the
    /// background, just before those run. Cleared on `sessionEntered` for
    /// it, or `sessionLeft` (it no longer exists).
    private(set) var requestedSessionId: String?
    var allLabels: [String] = []

    /// Distinct labels + project_ids in use across ALL of the user's
    /// sessions (not just the loaded 20-most-recent slice). Powers the
    /// sidebar filter dropdowns so values that live only on older
    /// sessions remain selectable. Refreshed on connect, on
    /// session_labels_updated, session_deleted, and session_entered.
    struct SessionFacets: Equatable {
        var labels: [String] = []
        var projectIds: [String] = []
    }
    var sessionFacets: SessionFacets = .init()
    /// ark projects, aggregated across every configured ark backend by the
    /// Relay aggregator. Each entry carries `serverId` so the UI can route
    /// single-project ops back to the right ark.
    var projects: [Project] = []
    /// Ring-buffered file-change events (project + workspace). Feeds the
    /// "Recent changes" view in the file browser.
    var fileChanges: [FileChangeEvent] = []
    private static let fileChangeBufferCap = 200

    /// Per-scope file-tree expansion state, keyed by `"<kind>:<targetId>"`.
    /// Survives sheet dismissals so reopening the file browser puts the
    /// user back in the same tree state — important on iPad where the
    /// browser is a sheet and gets dismissed every time a file is opened
    /// into a central tab. Ephemeral: cleared on disconnect alongside
    /// the rest of session state.
    var fileTreeExpanded: [String: [String: DirListing]] = [:]

    /// True while the central-pane file editor's underlying UITextView is
    /// first responder. The iPad layout uses this to silence its
    /// single-letter keyboard shortcuts ("/" and "m") while the user is
    /// typing — otherwise those keys never reach the editor.
    var editorFocused: Bool = false
    /// Counter that the editor wrapper observes; bumping it tells the
    /// active editor to `resignFirstResponder` (used by Escape from the
    /// iPad layout).
    var resignEditorFocusTrigger: Int = 0
    /// True while the message-input UITextView is first responder. Same
    /// purpose as `editorFocused` — UIKit-backed first-responder state
    /// is invisible to SwiftUI's `@FocusState`, so the iPad shortcut
    /// gate (`/`, `m`, Escape) reads this instead.
    var messageInputFocused: Bool = false
    /// Client-side system markers keyed by sessionId — appended to sessionMessages
    /// on resume so the user can see when a session ended within the app's lifetime.
    private var sessionMarkers: [String: [Message]] = [:]

    /// In-flight ark session compaction, keyed by Relay session_id. Set
    /// on `compaction_started`, cleared on any of `_completed`/`_failed`/
    /// `_skipped`. Presence for the active session drives the chip and
    /// disables the input.
    struct CompactingState: Equatable {
        let reason: String
        let inputTokens: Int?
        let contextWindow: Int?
    }
    var compacting: [String: CompactingState] = [:]

    /// Ark mid-turn activity — thinking traces, tool calls, tool
    /// results. Accumulated for the currently-viewed turn; cleared on
    /// text_done, sendMessage, or session change.
    enum AgentActivity: Identifiable, Equatable {
        case thinking(id: UUID, text: String)
        case toolCall(id: UUID, callId: String, name: String, input: JSONValue)
        case toolResult(id: UUID, callId: String, output: JSONValue, isError: Bool)

        var id: UUID {
            switch self {
            case .thinking(let id, _): return id
            case .toolCall(let id, _, _, _): return id
            case .toolResult(let id, _, _, _): return id
            }
        }
    }
    var activities: [AgentActivity] = []
    /// In-flight and recently-completed uploads. Shared between the
    /// chat attach flow and the file-browser upload flow — each row
    /// is tagged with `origin` and (for browser) the target so both
    /// surfaces can filter to just theirs. Successful rows self-fade
    /// after a short hold; failures persist until dismissed.
    var uploads: [UploadItem] = []
    /// Live cancel handles per upload id — outside the @Observable
    /// state so a hold on `ProgressiveUpload` doesn't churn view
    /// observers on every progress tick.
    @ObservationIgnored private var uploadOperations: [UUID: ProgressiveUpload] = [:]
    var sttAvailable = false
    var sttSettings: PlatformSettings?
    var outputMode: OutputMode = .speaker
    var isLiveMode = false

    enum OutputMode: String {
        case speaker, earpiece
    }

    // MARK: - Services

    private let authService: AuthService
    let apiClient: APIClient
    private let webSocketService = WebSocketService()
    private let speechService = SpeechRecognitionService()
    let audio = AudioViewModel()

    private var eventTask: Task<Void, Never>?
    /// The reconnect in progress, if any. Foregrounding and a dropped
    /// socket can both ask to reconnect at once; they share this one.
    private var reconnectTask: Task<Void, Never>?
    private var currentActivity: Activity<RelayActivityAttributes>?

    // Pending session — set immediately on sessionEntered so events route correctly
    // before the live-mode audio wait completes and the UI swaps.
    private var pendingSessionId: String?
    private var pendingAgentName: String?

    // Agent audio that arrives while waiting for operator audio to finish.
    // Flushed to the player only after the UI has swapped to the session view.
    private var pendingAudioHasStart = false
    private var pendingAudioChunks: [AudioChunkPayload] = []
    private var pendingAudioHasDone = false

    // Suppress the operator greeting sent on every fresh WebSocket connection.
    private var suppressNextGreeting = false

    private var isInSession: Bool {
        activeSessionId != nil || pendingSessionId != nil
    }

    var useLocalStt: Bool {
        UserDefaults.standard.string(forKey: "stt_local_provider") == "apple"
    }

    /// Live mode streams each utterance to Deepgram Flux (via the
    /// server), which decides when you've finished speaking.
    var useFluxStt: Bool {
        UserDefaults.standard.string(forKey: "stt_local_provider") == "deepgram-flux"
    }

    /// Latency breadcrumbs for one voice turn, from the moment the turn
    /// was judged over (Flux end of turn, or the local silence timeout
    /// in the file modes). Logged as `voice_timing` at the first audio.
    private struct VoiceTurnTiming {
        let mode: String
        let endedAt: Date
        var server: [String: JSONValue]?
        var transcriptMs: Int?
        var firstTextMs: Int?
    }
    private var voiceTiming: VoiceTurnTiming?

    private func voiceTimingMs() -> Int? {
        voiceTiming.map { Int(Date().timeIntervalSince($0.endedAt) * 1000) }
    }

    init(authService: AuthService) {
        self.authService = authService
        self.apiClient = APIClient(authService: authService)

        // Wire audio recording completion → send audio or transcribe locally
        audio.setup(
            onRecordingComplete: { [weak self] base64, format, fileURL in
                await self?.handleRecordingComplete(base64: base64, format: format, fileURL: fileURL)
            },
            onSpeechStarted: { [weak self] in
                guard let self else { return }
                guard await self.isLiveMode else { return }
                // Mark any in-progress streaming message as interrupted
                await MainActor.run {
                    if let idx = self.sessionMessages.indices.last,
                       self.sessionMessages[idx].isStreaming {
                        self.sessionMessages[idx].isStreaming = false
                        self.sessionMessages[idx].isInterrupted = true
                    }
                }
                // Signal backend to cancel the current agent turn
                print("[Relay] speech detected — sending interrupt")
                try? await self.webSocketService.send(.interrupt)
            }
        )

        // Streaming STT: the recorder emits start/audio/stop in order;
        // send them in that order on a single task.
        let (streamEvents, streamFeed) = AsyncStream.makeStream(of: AudioRecorderService.StreamEvent.self)
        audio.setStreamHandler { streamFeed.yield($0) }
        let ws = webSocketService
        Task.detached {
            for await event in streamEvents {
                await RelayViewModel.forward(event, via: ws)
            }
        }
    }

    // MARK: - Connection

    func connect() async {
        guard let token = authService.token else {
            print("[Relay] No token, cannot connect")
            return
        }

        // Retire the previous socket's consumer first: its stream ends when
        // we connect, and it must not then mark the new socket disconnected.
        eventTask?.cancel()
        await webSocketService.connect(token: token)
        connected = true

        // Start consuming events
        eventTask = Task { [weak self] in
            guard let self else { return }
            let stream = await webSocketService.events
            for await event in stream {
                await self.handleEvent(event)
            }
            guard !Task.isCancelled else { return }
            // Stream ended → disconnected
            ActivityLog.shared.add("ws_disconnected")
            // Any streaming-STT turn died with the socket.
            audio.streamEnded(id: nil)
            await MainActor.run {
                self.connected = false
                self.status = "disconnected"
            }
        }

        // A shortcut that launched the app asked for a session before we
        // were connected: open it now. (Reconnect resumes it itself.)
        if reconnectTask == nil, let sessionId = requestedSessionId {
            await resumeSession(sessionId)
        }

        // Fetch initial data
        await refreshAgents()
        await fetchSessions()
        await fetchStarredSessions()
        await fetchLabels()
        await fetchSessionFacets()
        await fetchProjects()
        await checkSttStatus()
        await fetchPlatformSettings()
    }

    func disconnect() async {
        eventTask?.cancel()
        eventTask = nil
        await webSocketService.disconnect()
        if isLiveMode { exitLiveMode() }
        audio.stopAudio()
        connected = false
        activeSessionId = nil
        activeAgentName = nil
        activeSessionLabels = []
        lobbyMessages = []
        sessionMessages = []
        sessions = []
        starredSessions = []
        fileTreeExpanded = [:]
        status = "idle"
        activeSpeaker = "operator"
    }

    func reconnect() async {
        if let inFlight = reconnectTask {
            await inFlight.value
            return
        }
        let task = Task { await performReconnect() }
        reconnectTask = task
        await task.value
        reconnectTask = nil
    }

    private func performReconnect() async {
        suppressNextGreeting = true
        // Capture before connect() runs. A shortcut's session wins over
        // the one we were in.
        let previousSessionId = requestedSessionId ?? activeSessionId
        let wasLiveMode = isLiveMode             // capture before connect() runs
        ActivityLog.shared.add("reconnect_started", context: [
            "session_id": previousSessionId as Any,
            "in_live_mode": wasLiveMode,
        ])
        await connect()
        // Backend's `is_live_mode` is a local variable re-initialised
        // to False on every fresh WS connect. Re-send our live-mode
        // state so TTS gating stays in sync — without this, a
        // reconnect-while-in-live-mode silently stops the backend
        // from emitting audio for subsequent turns, which in turn
        // leaves `suppressNextGreeting` stuck true on the client
        // (no `audioDone` ever arrives to clear it), compounding
        // into a persistent audio-dead state until app restart.
        if wasLiveMode && connected {
            try? await webSocketService.send(.setLiveMode(enabled: true))
        }
        // Re-enter the session we were in before the disconnect.
        // The backend will respond with sessionHistory (and possibly sessionEntered)
        // to re-establish the session context. If the session no longer exists,
        // the backend sends sessionLeft, which clears activeSessionId normally.
        if let sessionId = previousSessionId, connected {
            await resumeSession(sessionId)
        }
        ActivityLog.shared.add("reconnect_finished", context: [
            "connected": connected,
            "resumed_session_id": (connected ? previousSessionId : nil) as Any,
        ])
    }

    /// Resync state after returning from background. The connection may appear alive
    /// but the client could have missed messages (especially agent responses that
    /// completed in the background). Re-fetch session list and resume the active
    /// session if there is one to pull down the latest history.
    func resync() async {
        ActivityLog.shared.add("resync", context: [
            "session_id": activeSessionId as Any,
            "in_live_mode": isLiveMode,
        ])
        await fetchSessions()
        await fetchStarredSessions()
        await fetchSessionFacets()
        // Note: unlike `reconnect()`, this path reuses the EXISTING
        // WS. The backend only sends its operator greeting on fresh
        // connect, so there's nothing to suppress here. Setting
        // `suppressNextGreeting = true` on resync is wasteful AND
        // dangerous: no corresponding operator-text event ever
        // arrives to clear it (we're already in-session), and if
        // we're in live mode the flag then survives into subsequent
        // turns, silently dropping their audio_start events.
        if let sessionId = requestedSessionId ?? activeSessionId {
            await resumeSession(sessionId)
        }
    }

    /// Open a session on request from outside the app (home-screen
    /// shortcut). Safe to call before we're connected or while the socket
    /// is stale: the request is held until the server confirms it, and a
    /// reconnect or resync in the meantime opens it.
    func openRequestedSession(_ sessionId: String) async {
        ActivityLog.shared.add("open_requested_session", context: [
            "session_id": sessionId,
            "connected": connected,
            "active_session_id": activeSessionId as Any,
        ])
        requestedSessionId = sessionId
        if connected {
            await resumeSession(sessionId)
        }
    }

    // MARK: - Actions

    func sendMessage(_ text: String) async {
        // A follow-up user message implicitly interrupts any in-flight
        // agent turn. Close its streaming bubble locally right now so
        // the "thinking" dots go away immediately — the backend will
        // cancel the old task on its side, but that's a round-trip.
        if activeSessionId != nil {
            for i in sessionMessages.indices where sessionMessages[i].isStreaming {
                sessionMessages[i].isStreaming = false
                sessionMessages[i].isInterrupted = true
            }
            // Any activity from the interrupted turn is stale.
            activities.removeAll()
        }

        let message = Message(role: .user, textContent: text, createdAt: Date())
        if activeSessionId != nil {
            sessionMessages.append(message)
        } else {
            lobbyMessages.append(message)
        }

        do {
            try await webSocketService.send(.textInput(text: text, timezone: TimeZone.current.identifier))
        } catch {
            print("[Relay] Failed to send message: \(error)")
        }
    }

    /// Upload a file for the active session. The bytes are POSTed to
    /// `/v1/files`; if the session is ark-backed, the backend forwards them
    /// to ark on our behalf and the upload itself becomes the agent-visible
    /// "user attached a file" event. Appends a user message with the resulting
    /// attachment to the conversation log.
    @discardableResult
    func uploadAttachment(data: Data, filename: String, mimeType: String) async -> FileAttachment? {
        struct UploadResponse: Decodable {
            let file_id: String
            let filename: String
            let mime_type: String
            let size_bytes: Int
            let url: String
        }
        var path = "/v1/files"
        if let sid = activeSessionId,
           let encoded = sid.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            path += "?session_id=\(encoded)"
        }
        do {
            let resp: UploadResponse = try await apiClient.uploadMultipart(
                "POST", path: path,
                field: "file", filename: filename, mimeType: mimeType, data: data,
            )
            let att = FileAttachment(
                fileId: resp.file_id,
                filename: resp.filename,
                mimeType: resp.mime_type,
                sizeBytes: resp.size_bytes,
                url: resp.url,
            )
            let msg = Message(role: .user, textContent: "", createdAt: Date(), attachments: [att])
            if activeSessionId != nil {
                sessionMessages.append(msg)
            } else {
                lobbyMessages.append(msg)
            }
            return att
        } catch {
            print("[Relay] Upload failed: \(error)")
            return nil
        }
    }

    // ── Upload registry ─────────────────────────────────────────────

    /// Upload a chat attachment with live byte-level progress. Ends
    /// as a `FileAttachment` on a fresh user message. Progress feeds
    /// the shared `uploads` list, which the chat surface renders
    /// filtered to the current session.
    @discardableResult
    func uploadChatAttachment(
        data: Data, filename: String, mimeType: String,
    ) async -> FileAttachment? {
        struct UploadResponse: Decodable {
            let file_id: String
            let filename: String
            let mime_type: String
            let size_bytes: Int
            let url: String
        }
        let id = UUID()
        let sidForRow = activeSessionId
        // Register the row before kicking off the network call so the
        // strip appears instantly. Progress ticks flow in from the
        // upload delegate. The strip auto-fades on completion.
        uploads.append(UploadItem(
            id: id, origin: .chat,
            filename: filename, sizeBytes: Int64(data.count),
            uploadedBytes: 0, status: .uploading,
            error: nil,
            sessionId: sidForRow,
            target: nil,
            startedAt: Date(),
        ))

        var path = "/v1/files"
        if let sid = activeSessionId,
           let encoded = sid.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            path += "?session_id=\(encoded)"
        }
        let boundary = "Boundary-\(UUID().uuidString)"
        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: \(mimeType)\r\n\r\n".data(using: .utf8)!)
        body.append(data)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        var request = URLRequest(url: URL(string: "\(AppConfig.apiBase)\(path)")!)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        if let token = KeychainService.load() {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        do {
            let att = try await _runUpload(id: id, request: request, body: body) { respData in
                let decoded = try JSONDecoder().decode(UploadResponse.self, from: respData)
                let a = FileAttachment(
                    fileId: decoded.file_id, filename: decoded.filename,
                    mimeType: decoded.mime_type, sizeBytes: decoded.size_bytes,
                    url: decoded.url,
                )
                // Land the pill in the conversation before the row
                // fades out — same visual promise as web.
                let msg = Message(role: .user, textContent: "",
                                  createdAt: Date(), attachments: [a])
                if self.activeSessionId != nil {
                    self.sessionMessages.append(msg)
                } else {
                    self.lobbyMessages.append(msg)
                }
                return a
            }
            return att
        } catch {
            return nil
        }
    }

    /// Upload a file into a project/workspace directory via the file
    /// browser. Progress feeds the shared `uploads` list; the browser
    /// filters to `.browser` origin + its currently-visible target.
    @discardableResult
    func uploadBrowserFile(
        kind: APIClient.FsKind, targetId: String, targetDir: String,
        filename: String, data: Data, mimeType: String? = nil,
        server: String? = nil,
    ) async -> Bool {
        let id = UUID()
        let path = targetDir.isEmpty ? filename : "\(targetDir)/\(filename)"
        uploads.append(UploadItem(
            id: id, origin: .browser,
            filename: filename, sizeBytes: Int64(data.count),
            uploadedBytes: 0, status: .uploading,
            error: nil,
            sessionId: nil,
            target: UploadItem.Target(
                kind: kind, id: targetId, path: path, server: server,
            ),
            startedAt: Date(),
        ))

        // Build the fs URL the same way `writeFile` does.
        let base = kind == .project
            ? "/v1/projects/\(targetId)/files"
            : "/v1/agents/\(targetId)/workspace/files"
        let q = server?.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed).map { "?server=\($0)" } ?? ""
        let encodedPath = path.split(separator: "/")
            .map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }
            .joined(separator: "/")
        var request = URLRequest(url: URL(string: "\(AppConfig.apiBase)\(base)/\(encodedPath)\(q)")!)
        request.httpMethod = "PUT"
        request.setValue(mimeType ?? "application/octet-stream", forHTTPHeaderField: "Content-Type")
        if let token = KeychainService.load() {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        do {
            _ = try await _runUpload(id: id, request: request, body: data) { _ in true }
            return true
        } catch {
            return false
        }
    }

    /// Shared upload driver: bind a `ProgressiveUpload` to the given
    /// registry row, stream progress into `uploads`, register with
    /// `uploadOperations` so `cancelUpload` can find it, and route
    /// the response through the caller's `decode` closure. On
    /// success the row transitions to `.done` and auto-fades; on
    /// failure it flips to `.failed` and sticks until dismissed.
    private func _runUpload<T>(
        id: UUID, request: URLRequest, body: Data,
        decode: @escaping (Data) throws -> T,
    ) async throws -> T {
        let op = ProgressiveUpload { [weak self] sent, total in
            guard let self else { return }
            Task { @MainActor in
                if let idx = self.uploads.firstIndex(where: { $0.id == id }) {
                    self.uploads[idx].uploadedBytes = sent
                    // `total` from URLSession is authoritative — if it
                    // differs from the initial size (rare, on re-encoded
                    // multipart), trust it.
                    if total > 0 { self.uploads[idx].sizeBytes = total }
                }
            }
        }
        uploadOperations[id] = op
        defer { uploadOperations.removeValue(forKey: id) }
        do {
            let (respData, http) = try await op.upload(request: request, from: body)
            guard (200...299).contains(http.statusCode) else {
                _markFailed(id: id, error: "HTTP \(http.statusCode)")
                throw URLError(.badServerResponse)
            }
            let result = try decode(respData)
            _markDone(id: id)
            return result
        } catch is CancellationError {
            // Cancel already flipped the row to `.cancelled` in
            // `cancelUpload`; nothing else to do here.
            throw CancellationError()
        } catch {
            _markFailed(id: id, error: String(describing: error))
            throw error
        }
    }

    private func _markDone(id: UUID) {
        if let idx = uploads.firstIndex(where: { $0.id == id }) {
            uploads[idx].status = .done
            uploads[idx].uploadedBytes = uploads[idx].sizeBytes
        }
        // Auto-fade after a short hold so users see the "done" state.
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 900_000_000)
            await MainActor.run {
                self?.uploads.removeAll { $0.id == id }
            }
        }
    }

    /// DIAGNOSTIC (temporary): called when an in-session agent turn
    /// finished streaming text in live mode but we never saw a single
    /// `audio_start` / `audio_chunk` for it. Dumps a snapshot of the
    /// audio-relevant state to the console and appends a visible
    /// system-role message to the conversation so the user can see
    /// at a glance that this is the bug we're hunting. Remove once
    /// the live-mode-audio-stops bug is fixed.
    private func _markFailed(id: UUID, error: String) {
        if let idx = uploads.firstIndex(where: { $0.id == id }) {
            uploads[idx].status = .failed
            uploads[idx].error = error
        }
        // Failures persist until the user dismisses them.
    }

    func cancelUpload(_ id: UUID) {
        uploadOperations[id]?.cancel()
        uploadOperations.removeValue(forKey: id)
        if let idx = uploads.firstIndex(where: { $0.id == id }) {
            uploads[idx].status = .cancelled
        }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            await MainActor.run {
                self?.uploads.removeAll { $0.id == id }
            }
        }
    }

    func dismissUpload(_ id: UUID) {
        uploadOperations.removeValue(forKey: id)
        uploads.removeAll { $0.id == id }
    }

    nonisolated private static func forward(
        _ event: AudioRecorderService.StreamEvent, via ws: WebSocketService,
    ) async {
        switch event {
        case .start(let id, let sampleRate):
            try? await ws.send(.sttStreamStart(
                streamId: id, sampleRate: sampleRate,
                eotThreshold: LocalSttSettings.fluxEotThreshold,
                eotTimeoutMs: LocalSttSettings.fluxEotTimeoutMs,
                timezone: TimeZone.current.identifier,
            ))
        case .audio(let data):
            try? await ws.sendBinary(data)
        case .stop(let id, _):
            try? await ws.send(.sttStreamStop(streamId: id))
        }
    }

    func sendAudio(_ base64: String, format: String) async {
        print("[STT] sending audio_input: \(base64.count) base64 chars, format=\(format)")
        do {
            try await webSocketService.send(.audioInput(data: base64, format: format, timezone: TimeZone.current.identifier))
        } catch {
            print("[STT] Failed to send audio: \(error)")
        }
    }

    private func handleRecordingComplete(base64: String, format: String, fileURL: URL) async {
        voiceTiming = VoiceTurnTiming(mode: useLocalStt ? "apple" : "server", endedAt: Date())
        if useLocalStt {
            do {
                let text = try await speechService.transcribe(url: fileURL)
                guard !text.trimmingCharacters(in: .whitespaces).isEmpty else {
                    print("[STT][local] empty transcription, discarding")
                    try? FileManager.default.removeItem(at: fileURL)
                    return
                }
                print("[STT][local] transcribed: \"\(text)\"")
                try? FileManager.default.removeItem(at: fileURL)

                if await self.isLiveMode {
                    await MainActor.run { HapticService.impact(.light) }
                }
                await sendMessage(text)
            } catch {
                print("[STT][local] transcription failed: \(error)")
                try? FileManager.default.removeItem(at: fileURL)
            }
        } else {
            try? FileManager.default.removeItem(at: fileURL)
            await sendAudio(base64, format: format)
        }
    }

    func leaveSession() async {
        do {
            try await webSocketService.send(.leaveSession)
        } catch {
            print("[Relay] Failed to leave session: \(error)")
        }
    }

    func resumeSession(_ sessionId: String) async {
        do {
            try await webSocketService.send(.resumeSession(sessionId: sessionId))
        } catch {
            print("[Relay] Failed to resume session: \(error)")
        }
    }

    /// Ask the backend to stop the currently-running turn on this ark
    /// session. Server forwards ark's `stop`; ark cancels the turn and
    /// emits `done {stopped: true}` which rides back as
    /// `text_done {interrupted: true}` — the streaming bubble gets its
    /// interrupted affordance via the normal text_done path.
    func stopSession(_ sessionId: String) async {
        do {
            try await webSocketService.send(.stopSession(sessionId: sessionId))
        } catch {
            print("[Relay] Failed to stop session: \(error)")
        }
    }

    func renameSession(_ sessionId: String, name: String) async {
        do {
            try await webSocketService.send(.renameSession(sessionId: sessionId, name: name))
        } catch {
            print("[Relay] Failed to rename session: \(error)")
        }
    }

    func updateSessionLabels(_ sessionId: String, labels: [String]) async {
        do {
            try await webSocketService.send(.updateSessionLabels(sessionId: sessionId, labels: labels))
        } catch {
            print("[Relay] Failed to update session labels: \(error)")
        }
    }

    func deleteSession(_ sessionId: String) async {
        do {
            try await apiClient.delete(path: "/v1/sessions/\(sessionId)")
            sessions.removeAll { $0.sessionId == sessionId }
            starredSessions.removeAll { $0.sessionId == sessionId }
            if activeSessionId == sessionId {
                activeSessionId = nil
                activeAgentName = nil
                activeSessionLabels = []
                sessionMessages = []
                activeSpeaker = "operator"
                status = "ready"
                audio.handleSessionChange(newSessionId: nil)
            }
        } catch {
            print("[Relay] Failed to delete session: \(error)")
        }
    }

    /// Trigger ark session compaction. The visible UI update (chip on,
    /// then divider added on completion) arrives via the WS event
    /// stream, not this call's return. Throws on HTTP error so callers
    /// can surface the message to the user.
    func compactSession(_ sessionId: String) async throws {
        _ = try await apiClient.compactSession(sessionId)
    }

    /// Reassign / detach a session's ark project binding. On success
    /// mirrors the updated `projectId`/`projectServerId` into local state
    /// immediately so the sidebar chip flips without waiting for the WS
    /// echo. The transcript divider still comes via the WS event stream.
    func setSessionProject(
        _ sessionId: String, projectId: String?,
    ) async throws {
        let updated = try await apiClient.setSessionProject(sessionId, projectId: projectId)
        updateSession(sessionId) {
            $0.projectId = updated.projectId
            $0.projectServerId = updated.projectServerId
        }
        // Update filter dropdown facets — the reassignment may have
        // just made a project unused or newly-used.
        await fetchSessionFacets()
    }

    func refreshAgents() async {
        do {
            let fetched: [Agent] = try await apiClient.request("GET", path: "/v1/agents?include_operator=true")
            agents = fetched
        } catch {
            print("[Relay] Failed to fetch agents: \(error)")
        }
    }

    func fetchLabels() async {
        struct LabelDTO: Decodable { let label_id: String; let name: String }
        do {
            let fetched: [LabelDTO] = try await apiClient.request("GET", path: "/v1/labels")
            allLabels = fetched.map(\.name).sorted()
        } catch {
            print("[Relay] Failed to fetch labels: \(error)")
        }
    }

    /// What the sessions list is showing. Remembered so background
    /// refreshes (session entered, left, created) reload the current
    /// search/filter instead of resetting to the newest page.
    private struct SessionQuery {
        var search: String?
        var label: String?
        var project: String?
        var limit = RelayViewModel.sessionPage
    }

    nonisolated static let sessionPage = 30
    private var sessionQuery = SessionQuery()
    private var sessionFetchSeq = 0
    /// The last fetch filled its page, so there may be more to load.
    var sessionsHasMore = false

    /// Fetch the sessions list. Passing any argument sets a new query and
    /// starts back at one page; no arguments reloads the current one. With
    /// `search` the server ranks by relevance across message text and
    /// attaches a snippet (`match`) to each result.
    func fetchSessions(
        search: String? = nil,
        label: String? = nil,
        project: String? = nil,
    ) async {
        if search != nil || label != nil || project != nil {
            sessionQuery = SessionQuery(search: search, label: label, project: project)
        }
        await loadSessions()
    }

    /// Percent-encode a query value, including the `&`, `=`, `+`, `#`
    /// and `?` that `.urlQueryAllowed` lets through.
    nonisolated private static func queryEscape(_ value: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+#?")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    func loadMoreSessions() async {
        sessionQuery.limit += Self.sessionPage
        await loadSessions()
    }

    private func loadSessions() async {
        let q = sessionQuery
        sessionFetchSeq += 1
        let seq = sessionFetchSeq
        var params = ["limit=\(q.limit)"]
        func add(_ name: String, _ value: String?) {
            guard let v = value?.trimmingCharacters(in: .whitespaces), !v.isEmpty else { return }
            params.append("\(name)=\(Self.queryEscape(v))")
        }
        add("search", q.search)
        add("label", q.label)
        add("project", q.project)
        let query = params.joined(separator: "&")
        do {
            let fetched: [Session] = try await apiClient.request("GET", path: "/v1/sessions?\(query)")
            // Overlapping fetches: only the latest may land.
            guard seq == sessionFetchSeq else { return }
            sessions = fetched
            sessionsHasMore = fetched.count >= q.limit
        } catch {
            print("[Relay] Failed to fetch sessions: \(error)")
        }
    }

    // MARK: - Starred sessions

    /// Apply a change to a session in both the recent and starred lists.
    func updateSession(_ sessionId: String, _ change: (inout Session) -> Void) {
        if let idx = sessions.firstIndex(where: { $0.sessionId == sessionId }) {
            change(&sessions[idx])
        }
        if let idx = starredSessions.firstIndex(where: { $0.sessionId == sessionId }) {
            change(&starredSessions[idx])
        }
    }

    private var starredFetchSeq = 0

    func fetchStarredSessions() async {
        starredFetchSeq += 1
        let seq = starredFetchSeq
        do {
            let fetched: [Session] = try await apiClient.request(
                "GET", path: "/v1/sessions?starred=true",
            )
            guard seq == starredFetchSeq else { return }
            starredSessions = fetched
            QuickActions.update(starred: fetched)
        } catch {
            print("[Relay] Failed to fetch starred sessions: \(error)")
        }
    }

    func isStarred(_ sessionId: String) -> Bool {
        starredSessions.contains { $0.sessionId == sessionId }
            || sessions.first { $0.sessionId == sessionId }?.starred == true
    }

    /// Star (added at the end of the list) or unstar a session. Updates
    /// local state right away; the server's answer settles the order.
    func setStarred(_ sessionId: String, _ starred: Bool) async {
        updateSession(sessionId) { $0.starred = starred }
        if starred {
            if !starredSessions.contains(where: { $0.sessionId == sessionId }),
               var session = sessions.first(where: { $0.sessionId == sessionId })
            {
                session.starred = true
                session.match = nil
                starredSessions.append(session)
            }
        } else {
            starredSessions.removeAll { $0.sessionId == sessionId }
        }
        struct Body: Encodable { let starred: Bool }
        do {
            let result: StarredSessionsPayload = try await apiClient.request(
                "PUT", path: "/v1/sessions/\(sessionId)/star", body: Body(starred: starred),
            )
            applyStarredOrder(result.sessionIds)
        } catch {
            print("[Relay] Failed to set star: \(error)")
            await fetchStarredSessions()
        }
    }

    func toggleStarred(_ sessionId: String) {
        let starred = isStarred(sessionId)
        Task { await setStarred(sessionId, !starred) }
    }

    /// Drag-to-reorder in the Starred list.
    func moveStarred(fromOffsets source: IndexSet, toOffset destination: Int) {
        starredSessions.move(fromOffsets: source, toOffset: destination)
        let ids = starredSessions.map(\.sessionId)
        struct Body: Encodable { let session_ids: [String] }
        Task {
            do {
                let result: StarredSessionsPayload = try await apiClient.request(
                    "PUT", path: "/v1/sessions/starred", body: Body(session_ids: ids),
                )
                applyStarredOrder(result.sessionIds)
            } catch {
                print("[Relay] Failed to reorder starred sessions: \(error)")
                await fetchStarredSessions()
            }
        }
    }

    /// Drag-and-drop reorder (iPad sidebar): dropping `sessionId` onto
    /// `targetId` puts it in the target's place.
    func moveStarred(_ sessionId: String, onto targetId: String) {
        guard let from = starredSessions.firstIndex(where: { $0.sessionId == sessionId }),
              let to = starredSessions.firstIndex(where: { $0.sessionId == targetId })
        else { return }
        moveStarred(fromOffsets: IndexSet(integer: from), toOffset: from < to ? to + 1 : to)
    }

    /// Bring local state in line with the server's starred order: reorder
    /// in place when we already have every session, otherwise refetch.
    func applyStarredOrder(_ ids: [String]) {
        let idSet = Set(ids)
        for i in sessions.indices {
            sessions[i].starred = idSet.contains(sessions[i].sessionId)
        }
        let byId = Dictionary(
            starredSessions.map { ($0.sessionId, $0) }, uniquingKeysWith: { a, _ in a },
        )
        let reordered = ids.compactMap { byId[$0] }
        if reordered.count == ids.count {
            if reordered.map(\.sessionId) != starredSessions.map(\.sessionId) {
                starredSessions = reordered
            }
        } else {
            Task { await fetchStarredSessions() }
        }
        QuickActions.update(starred: starredSessions)
    }

    /// Fetch distinct labels + project_ids across the user's full
    /// session history. Values here populate the sidebar's filter
    /// dropdowns so options on older sessions (past the 20-most-recent
    /// cap in `fetchSessions`) still show up.
    func fetchSessionFacets() async {
        struct FacetsDTO: Decodable {
            let labels: [String]
            let project_ids: [String]
        }
        do {
            let fetched: FacetsDTO = try await apiClient.request(
                "GET", path: "/v1/sessions/facets",
            )
            sessionFacets = SessionFacets(
                labels: fetched.labels,
                projectIds: fetched.project_ids,
            )
        } catch {
            print("[Relay] Failed to fetch session facets: \(error)")
        }
    }

    func fetchProjects() async {
        do {
            let fetched = try await apiClient.listProjects()
            projects = fetched
        } catch {
            // Non-ark setups will fail or return empty — keep quiet.
            print("[Relay] Failed to fetch projects: \(error)")
        }
    }

    /// Append to the ring-buffered file-change log, dropping the oldest
    /// entry when we cross the cap.
    func appendFileChange(_ ev: FileChangeEvent) {
        var next = fileChanges
        next.append(ev)
        if next.count > Self.fileChangeBufferCap {
            next.removeFirst(next.count - Self.fileChangeBufferCap)
        }
        fileChanges = next
    }

    func setOutputMode(_ mode: OutputMode) {
        outputMode = mode
        audio.setEarpieceMode(mode == .earpiece)

        do {
            if mode == .earpiece {
                try AudioSessionManager.configure(.earpiece)
            } else {
                try AudioSessionManager.configure(.playback)
            }
        } catch {
            print("[Relay] Failed to set output mode: \(error)")
        }
    }

    func toggleMute() {
        audio.isMuted.toggle()
        if isLiveMode { updateLiveActivity() }
    }

    func enterLiveMode(trigger: String = "user") {
        isLiveMode = true
        // Defensive: a stuck `suppressNextGreeting` from an earlier
        // reconnect-in-live-mode would silently drop audio_start
        // events for subsequent turns. Toggling live mode is the
        // user's natural "fix it" gesture, so make sure the flag is
        // cleared when they do.
        suppressNextGreeting = false
        ChimeGenerator.playLiveStart()
        // Local backstop for a turn the server never ends: a little past
        // Flux's own silence timeout.
        audio.startListening(
            streaming: useFluxStt,
            streamSilenceCapMs: LocalSttSettings.fluxEotTimeoutMs + 2000,
        )
        startLiveActivity()
        Task { try? await webSocketService.send(.setLiveMode(enabled: true)) }
        ActivityLog.shared.add("live_mode_entered", context: [
            "trigger": trigger,
            "active_session_id": activeSessionId as Any,
            "active_agent": activeAgentName as Any,
        ])
    }

    func exitLiveMode(trigger: String = "user") {
        isLiveMode = false
        // Mirror of `enterLiveMode` — belt-and-suspenders clear of
        // the suppress flag so a user toggling off/on actually
        // resets the state the stuck-audio bug relies on.
        suppressNextGreeting = false
        audio.stopListening()
        audio.stopAudio()
        endLiveActivity()
        Task { await SilentKeepAlive.shared.stop() }
        Task { try? await webSocketService.send(.setLiveMode(enabled: false)) }
        ActivityLog.shared.add("live_mode_exited", context: [
            "trigger": trigger,
            "active_session_id": activeSessionId as Any,
        ])
    }

    func stopAudio() {
        audio.stopAudio()
    }

    /// One `voice_timing` entry per turn, at its first audio: how long
    /// after the turn ended the transcript, the first reply text and the
    /// first audio arrived. In Flux mode `server` adds Flux's own wait
    /// after your last word (`endpoint_delay_ms`).
    private func logVoiceTiming() {
        guard let t = voiceTiming else { return }
        voiceTiming = nil
        var context: [String: Any] = [
            "mode": t.mode,
            "transcript_ms": t.transcriptMs as Any,
            "first_text_ms": t.firstTextMs as Any,
            "first_audio_ms": voiceTimingMs(from: t) as Any,
        ]
        if let server = t.server { context["server"] = server.mapValues(\.anyValue) }
        print("[voice-timing] \(context)")
        ActivityLog.shared.add("voice_timing", context: context)
    }

    private func voiceTimingMs(from t: VoiceTurnTiming) -> Int {
        Int(Date().timeIntervalSince(t.endedAt) * 1000)
    }

    // MARK: - Live Activity

    private func startLiveActivity() {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            print("[LiveActivity] Activities not enabled")
            return
        }

        let initialState = RelayActivityAttributes.ContentState(
            isMuted: audio.isMuted,
            agentName: activeAgentName ?? "Relay",
            status: status
        )

        do {
            let activity = try Activity.request(
                attributes: RelayActivityAttributes(),
                content: .init(state: initialState, staleDate: nil),
                pushType: nil
            )
            currentActivity = activity
            print("[LiveActivity] Started: \(activity.id)")
        } catch {
            print("[LiveActivity] Failed to start: \(error)")
        }
    }

    private func updateLiveActivity() {
        guard let activity = currentActivity else { return }

        let updatedState = RelayActivityAttributes.ContentState(
            isMuted: audio.isMuted,
            agentName: activeAgentName ?? "Relay",
            status: status
        )

        // ActivityKit's Activity is thread-safe but not marked Sendable.
        nonisolated(unsafe) let sendableActivity = activity
        Task {
            await sendableActivity.update(
                ActivityContent(state: updatedState, staleDate: nil)
            )
        }
    }

    private func endLiveActivity() {
        guard let activity = currentActivity else { return }

        let finalState = RelayActivityAttributes.ContentState(
            isMuted: false,
            agentName: activeAgentName ?? "Relay",
            status: "ended"
        )

        // ActivityKit's Activity is thread-safe but not marked Sendable.
        nonisolated(unsafe) let sendableActivity = activity
        Task {
            await sendableActivity.end(
                ActivityContent(state: finalState, staleDate: nil),
                dismissalPolicy: .immediate
            )
            print("[LiveActivity] Ended: \(sendableActivity.id)")
        }

        currentActivity = nil
    }

    // MARK: - Private

    private func checkSttStatus() async {
        do {
            struct SttStatus: Codable { let available: Bool }
            let result: SttStatus = try await apiClient.request("GET", path: "/v1/agents/stt/status")
            sttAvailable = result.available
        } catch {
            sttAvailable = false
        }
    }

    func fetchPlatformSettings() async {
        do {
            let settings: PlatformSettings = try await apiClient.request("GET", path: "/v1/platform/settings")
            sttSettings = settings

            // VAD params are per-device now (see LocalSttSettings).
            // `resolve…` returns the local value if set; if the local
            // store is empty on this install, it seeds from the
            // server-provided value (one-time migration) and persists
            // locally. From then on, server values for these keys
            // are ignored.
            let silenceDb = LocalSttSettings.resolveSilenceThresholdDb(
                serverFallback: settings.sttSilenceThresholdDb,
            )
            let silenceMs = LocalSttSettings.resolveSilenceTimeoutMs(
                serverFallback: settings.sttSilenceTimeoutMs,
            )
            let minDur = LocalSttSettings.resolveMinDurationMs(
                serverFallback: settings.sttMinDurationMs,
            )
            let attack = LocalSttSettings.resolveAttackDebounceMs(
                serverFallback: settings.sttAttackDebounceMs,
            )
            audio.updateSettings(
                silenceThresholdDb: Float(silenceDb),
                silenceTimeoutMs: silenceMs,
                minDurationMs: minDur,
                attackDebounceMs: attack,
            )
        } catch {
            print("[Relay] Failed to fetch platform settings: \(error)")
        }
    }

    private func handleEvent(_ event: WebSocketEvent) {
        switch event {
        case .stateUpdate(let payload):
            activeSpeaker = payload.activeSpeaker
            status = payload.status
            if isLiveMode { updateLiveActivity() }
            // Restore the streaming placeholder (three-dot indicator) when resuming
            // a session whose agent is still working in the background. The placeholder
            // was lost when session_history overwrote sessionMessages.
            if isInSession, payload.status == "processing",
               sessionMessages.last?.isStreaming != true {
                sessionMessages.append(Message(role: .agent, textContent: "", createdAt: Date(), isStreaming: true))
            }

        case .text(let payload):
            if voiceTiming?.firstTextMs == nil, payload.speaker == "operator", let ms = voiceTimingMs() {
                voiceTiming?.firstTextMs = ms
            }
            if suppressNextGreeting && payload.speaker == "operator" {
                if !isLiveMode { suppressNextGreeting = false }
                break
            }
            // If the event is targeted at a specific session and that
            // session isn't the one we're viewing, skip the live append —
            // the server has already persisted, the unread badge will
            // signal, and history-on-resume will replay it when the user
            // navigates over.
            if let targetSid = payload.sessionId, targetSid != activeSessionId {
                break
            }
            let role: Message.MessageRole = payload.speaker == "operator" ? .operator : .agent
            // Only cross-session injected `text` events carry a
            // sessionId in payload — that's how we distinguish them
            // from the session's own greetings/responses (which use
            // the same wire type). Tag only injected messages with
            // the source speaker so the boundary header shows up
            // exclusively when a *different* agent has spoken.
            let isInjected = payload.sessionId != nil
            var meta: MessageMetadata? = nil
            if role == .agent && isInjected {
                var m = MessageMetadata()
                m.speaker = payload.speaker
                meta = m
            }
            let msg = Message(
                role: role, textContent: payload.text, createdAt: Date(),
                metadata: meta,
            )
            if isInSession {
                sessionMessages.append(msg)
            } else {
                lobbyMessages.append(msg)
            }

        case .handoff(let payload):
            if payload.playEarcon && isLiveMode {
                HapticService.notification(.success)
            }

        case .sessionEntered(let payload):
            if payload.sessionId == requestedSessionId { requestedSessionId = nil }
            ActivityLog.shared.add("session_entered", context: [
                "session_id": payload.sessionId,
                "agent_name": payload.agentName,
                "labels": payload.labels,
                "in_live_mode": isLiveMode,
            ])
            if payload.sessionId == activeSessionId && pendingSessionId == nil {
                // Re-entry of the session we're already showing (an older
                // server re-syncing us): no handoff, so no chime and no
                // clearing — the session_history that follows refreshes it.
                activeAgentName = payload.agentName
                activeSessionLabels = payload.labels
            } else if isLiveMode {
                // Stage the session immediately so incoming events route to sessionMessages.
                // The UI swap (activeSessionId) waits for operator audio to finish.
                pendingSessionId = payload.sessionId
                pendingAgentName = payload.agentName
                activeSessionLabels = payload.labels
                sessionMessages = []
                activities.removeAll()
                Task {
                    await audio.player.waitUntilFinished()
                    guard pendingSessionId != nil else { return }  // session was cancelled
                    ChimeGenerator.play()
                    activeSessionId = pendingSessionId
                    activeAgentName = pendingAgentName
                    pendingSessionId = nil
                    pendingAgentName = nil
                    audio.handleSessionChange(newSessionId: payload.sessionId)
                    updateLiveActivity()
                    // Flush any agent audio that arrived during the operator audio wait
                    if pendingAudioHasStart {
                        await audio.player.start()
                        pendingAudioHasStart = false
                    }
                    for chunk in pendingAudioChunks {
                        await audio.player.enqueue(chunk)
                    }
                    pendingAudioChunks = []
                    if pendingAudioHasDone {
                        await audio.player.done()
                        pendingAudioHasDone = false
                    }
                    await fetchSessions()
                    await fetchSessionFacets()
                }
            } else {
                activeSessionId = payload.sessionId
                activeAgentName = payload.agentName
                activeSessionLabels = payload.labels
                sessionMessages = []
                activities.removeAll()
                audio.handleSessionChange(newSessionId: payload.sessionId)
                Task { await fetchSessions() }
                // A freshly-created session may introduce a new
                // project_id the facets endpoint didn't know about.
                Task { await fetchSessionFacets() }
            }

        case .sessionLeft(let payload):
            // A resume that failed (session gone) also ends here; don't
            // keep retrying it on every reconnect.
            if payload.reason == "session_not_found_on_resume" { requestedSessionId = nil }
            audio.stopAudio()
            let oldSessionId = activeSessionId
            let oldAgentName = activeAgentName
            pendingSessionId = nil
            pendingAgentName = nil
            pendingAudioHasStart = false
            pendingAudioChunks = []
            pendingAudioHasDone = false

            // Build a system marker capturing what just happened so the user
            // can see (in both the now-cleared session log on resume, and in
            // the lobby) that they were dumped out.
            if let sid = oldSessionId {
                let now = Date()
                let sessionMarker = Message(role: .system, textContent: "Left session", createdAt: now)
                let lobbyLabel = oldAgentName.map { "Left session with \($0)" } ?? "Left session"
                let lobbyMarker = Message(role: .system, textContent: lobbyLabel, createdAt: now)
                sessionMarkers[sid, default: []].append(sessionMarker)
                lobbyMessages.append(lobbyMarker)
                if isLiveMode { ChimeGenerator.playSessionLeave() }
            }
            var ctx: [String: Any] = [
                "previous_session_id": oldSessionId as Any,
                "previous_agent": oldAgentName as Any,
                "in_live_mode": isLiveMode,
                "reason": payload.reason as Any,
            ]
            // Server-reported session_id is the one the server just left us
            // out of — useful when it differs from what the client thought
            // was active (e.g. resume-of-missing-session edge case).
            if let serverSid = payload.sessionId {
                ctx["server_session_id"] = serverSid
            }
            // Spread `detail` keys into the context so the JSON dump shows
            // the matched text, target agent, etc. on individual lines
            // rather than as a nested blob.
            if let detail = payload.detail {
                for (k, v) in detail { ctx[k] = v.anyValue }
            }
            ActivityLog.shared.add("session_left", context: ctx)

            activeSessionId = nil
            activeAgentName = nil
            activeSessionLabels = []
            sessionMessages = []
            activities.removeAll()
            audio.handleSessionChange(newSessionId: nil)
            if isLiveMode { updateLiveActivity() }
            if oldSessionId != nil {
                Task { await fetchSessions() }
            }

        case .sessionHistory(let payload):
            var messages = payload.messages.map { $0.toMessage() }
            if let sid = activeSessionId ?? pendingSessionId,
               let markers = sessionMarkers[sid], !markers.isEmpty {
                messages.append(contentsOf: markers)
            }
            sessionMessages = messages

        case .sessionNamed(let payload):
            updateSession(payload.sessionId) { $0.name = payload.name }

        case .sessionRenamed(let payload):
            updateSession(payload.sessionId) { $0.name = payload.name }

        case .sessionLabelsUpdated(let payload):
            updateSession(payload.sessionId) { $0.labels = payload.labels }
            if activeSessionId == payload.sessionId {
                activeSessionLabels = payload.labels
            }
            Task { await fetchLabels() }
            Task { await fetchSessionFacets() }

        case .sessionStatus(let payload):
            updateSession(payload.sessionId) { $0.status = payload.status }
            // A reply that finished in the background for the session we're
            // showing ("paused", or "active" when we'd re-entered it). Resume
            // to pull fresh history and clear the thinking indicator; for the
            // session we're in, the server only resends its state.
            if payload.sessionId == activeSessionId && (payload.status == "paused" || payload.status == "active") {
                Task { await resumeSession(payload.sessionId) }
            }

        case .starredSessions(let payload):
            applyStarredOrder(payload.sessionIds)

        case .sessionUnread(let payload):
            updateSession(payload.sessionId) { $0.hasUnread = payload.hasUnread }

        case .sessionDeleted(let payload):
            audio.stopAudio()
            sessions.removeAll { $0.sessionId == payload.sessionId }
            starredSessions.removeAll { $0.sessionId == payload.sessionId }
            if activeSessionId == payload.sessionId {
                activeSessionId = nil
                activeAgentName = nil
                activeSessionLabels = []
                sessionMessages = []
                audio.handleSessionChange(newSessionId: nil)
            }
            // Delete may have removed the last session under a given
            // label / project — refresh the facets so those drop out
            // of the filter dropdowns.
            Task { await fetchSessionFacets() }

        case .textStart(let payload):
            if suppressNextGreeting && payload.speaker == "operator" { break }
            guard isInSession else { break }
            let role: Message.MessageRole = payload.speaker == "operator" ? .operator : .agent
            // Defensive: any prior bubble still marked streaming was
            // orphaned (a cancelled turn that never emitted its text_done).
            // Close it so its thinking dots go away instead of lingering
            // behind the new turn's bubble.
            for i in sessionMessages.indices where sessionMessages[i].isStreaming
                && !(sessionMessages[i].textContent.isEmpty && i == sessionMessages.count - 1
                     && sessionMessages[i].role == role) {
                sessionMessages[i].isStreaming = false
                sessionMessages[i].isInterrupted = true
            }
            // Reuse the placeholder added by the processing state_update if present.
            if let last = sessionMessages.last, last.isStreaming, last.textContent.isEmpty, last.role == role {
                break
            }
            sessionMessages.append(Message(role: role, textContent: "", createdAt: Date(), isStreaming: true))

        case .textDelta(let payload):
            if voiceTiming?.firstTextMs == nil, let ms = voiceTimingMs() { voiceTiming?.firstTextMs = ms }
            guard isInSession, !sessionMessages.isEmpty else { break }
            let lastIdx = sessionMessages.count - 1
            if sessionMessages[lastIdx].isStreaming {
                sessionMessages[lastIdx].textContent += payload.delta
            }
            // Once visible text starts flowing, hide the activity strip
            // — the bubble itself is now the progress indicator. Any
            // mid-response tool call re-populates it. Guard on isEmpty
            // so we don't fire an observation on every delta.
            if !activities.isEmpty {
                activities.removeAll()
            }

        case .textDone(let payload):
            guard isInSession, !sessionMessages.isEmpty else { break }
            let lastIdx = sessionMessages.count - 1
            if sessionMessages[lastIdx].isStreaming {
                sessionMessages[lastIdx].textContent = payload.text
                sessionMessages[lastIdx].isStreaming = false
                if let meta = payload.metadata {
                    sessionMessages[lastIdx].metadata = meta
                }
                if sessionMessages[lastIdx].createdAt == nil {
                    sessionMessages[lastIdx].createdAt = Date()
                }
                // Stop button was pressed — mark the bubble so the
                // interrupted affordance (little x-circle icon) shows.
                if payload.interrupted == true {
                    sessionMessages[lastIdx].isInterrupted = true
                }
            }
            // Turn's over — clear the "current activity" strip. The
            // bubble now shows the response itself.
            activities.removeAll()

        case .audioStart(let payload):
            guard isLiveMode else { break }
            // The suppress flag only exists to drop the operator's
            // post-connect greeting that fires on fresh WS. Guard on
            // speaker so an agent turn's audio_start isn't collateral
            // damage — otherwise a stuck flag (from a reconnect that
            // never saw its corresponding audio_done, say) silently
            // kills audio for every subsequent agent turn. Mirror of
            // the `.text` handler's logic.
            if suppressNextGreeting && payload.speaker == "operator" {
                suppressNextGreeting = false
                break
            }
            if pendingSessionId != nil {
                pendingAudioHasStart = true
                break
            }
            print("[TTS][relay] audio_start from \(payload.speaker)")
            Task { await audio.player.start() }

        case .audioChunk(let payload):
            guard isLiveMode else { break }
            logVoiceTiming()
            // Mirror of the .audioStart speaker guard — only drop
            // operator-greeting audio when the suppress flag is on;
            // never collateral-damage an agent turn's chunks.
            if suppressNextGreeting && payload.speaker == "operator" { break }
            if pendingSessionId != nil {
                pendingAudioChunks.append(payload)
                break
            }
            print("[TTS][relay] audio_chunk seq=\(payload.sequence) (\(payload.data.count) b64 chars)")
            Task { await audio.player.enqueue(payload) }

        case .audioDone(let payload):
            guard isLiveMode else { break }
            // Clear the suppress flag for the operator greeting's
            // own audio_done — but if an agent turn's audio_done
            // arrives first (because the greeting path was skipped
            // on the server for some reason), fall through to the
            // normal "turn ended, swap thinking tone" handling
            // instead of also eating that terminal event.
            if suppressNextGreeting && payload.speaker == "operator" {
                suppressNextGreeting = false
                break
            }
            if pendingSessionId != nil {
                pendingAudioHasDone = true
                break
            }
            print("[TTS][relay] audio_done from \(payload.speaker)")
            Task { await audio.player.done() }

        case .sttStreamEnd(let payload):
            print("[STT][stream] server ended stream \(payload.streamId.map(String.init) ?? "-") (\(payload.reason))")
            audio.streamEnded(id: payload.streamId)
            if ["model", "timeout", "manual", "max_duration", "closed"].contains(payload.reason) {
                voiceTiming = VoiceTurnTiming(mode: "flux", endedAt: Date(), server: payload.timings)
            }
            ActivityLog.shared.add("stt_stream_end", context: [
                "stream_id": payload.streamId as Any,
                "reason": payload.reason,
                "timings": (payload.timings ?? [:]).mapValues(\.anyValue),
            ])

        case .transcription(let payload):
            print("[STT] transcription received: \"\(payload.text)\"")
            if voiceTiming?.transcriptMs == nil, let ms = voiceTimingMs() { voiceTiming?.transcriptMs = ms }
            if isLiveMode { HapticService.impact(.light) }
            let msg = Message(role: .user, textContent: payload.text, createdAt: Date())
            if isInSession {
                sessionMessages.append(msg)
            } else {
                lobbyMessages.append(msg)
            }

        case .agentFile(let payload):
            // Same attachment shape the backend sends in session history.
            guard isInSession, payload.sessionId == activeSessionId else { break }
            sessionMessages.append(Message(
                role: .agent,
                textContent: payload.description ?? "",
                attachments: [payload.attachment]
            ))

        case .projectFileChanged(let payload):
            appendFileChange(.init(
                ts: Date(),
                kind: .project,
                scope: payload.projectId,
                path: payload.path,
                change: FileChangeEvent.Change(rawValue: payload.change) ?? .modified,
            ))

        case .workspaceFileChanged(let payload):
            appendFileChange(.init(
                ts: Date(),
                kind: .workspace,
                scope: payload.agentName,
                path: payload.path,
                change: FileChangeEvent.Change(rawValue: payload.change) ?? .modified,
            ))

        case .agentActivity(let payload):
            // Only track activity for the currently-viewed session — the
            // strip reflects "what is THIS session doing right now."
            guard payload.sessionId == activeSessionId else { break }
            switch payload.kind {
            case "thinking":
                let delta = payload.detail.stringForKey("delta") ?? ""
                // Fold consecutive thinking deltas into the last entry
                // so the strip shows one growing "thinking" item rather
                // than a new row per token.
                if let last = activities.last,
                   case .thinking(let id, let existing) = last {
                    activities[activities.count - 1] = .thinking(id: id, text: existing + delta)
                } else {
                    activities.append(.thinking(id: UUID(), text: delta))
                }
            case "tool_call":
                let callId = payload.detail.stringForKey("id") ?? ""
                let name = payload.detail.stringForKey("name") ?? "tool"
                let input = payload.detail.valueForKey("input") ?? .null
                activities.append(.toolCall(
                    id: UUID(), callId: callId, name: name, input: input,
                ))
            case "tool_result":
                let callId = payload.detail.stringForKey("id") ?? ""
                let output = payload.detail.valueForKey("output") ?? .null
                let isError = payload.detail.boolForKey("error") ?? false
                activities.append(.toolResult(
                    id: UUID(), callId: callId, output: output, isError: isError,
                ))
            default:
                break
            }

        case .compactionStarted(let payload):
            compacting[payload.sessionId] = CompactingState(
                reason: payload.reason,
                inputTokens: payload.inputTokens,
                contextWindow: payload.contextWindow,
            )

        case .compactionCompleted(let payload):
            compacting.removeValue(forKey: payload.sessionId)
            // Append the summary marker inline only if it's for the
            // session we're currently viewing. Non-active sessions pick
            // up the marker next time they're resumed via session_history.
            if payload.sessionId == activeSessionId {
                var meta = MessageMetadata()
                meta.reason = payload.reason
                sessionMessages.append(Message(
                    role: .compaction,
                    textContent: payload.summary,
                    createdAt: Date(),
                    metadata: meta,
                ))
            }

        case .compactionFailed(let payload):
            compacting.removeValue(forKey: payload.sessionId)
            print("[Relay] compaction failed [\(payload.code)]: \(payload.message)")

        case .compactionSkipped(let payload):
            compacting.removeValue(forKey: payload.sessionId)
            _ = payload  // no visible UI — the chip just goes away

        case .sessionError(let payload):
            // Only surface inline if it concerns the currently-open
            // session; non-active sessions pick up the marker next
            // resume via session_history. Sweep any in-flight
            // streaming bubble to interrupted so the thinking dots
            // stop, then drop the error divider immediately below.
            if payload.sessionId == activeSessionId {
                for i in sessionMessages.indices where sessionMessages[i].isStreaming {
                    sessionMessages[i].isStreaming = false
                    sessionMessages[i].isInterrupted = true
                }
                var meta = MessageMetadata()
                meta.code = payload.code
                meta.message = payload.message
                sessionMessages.append(Message(
                    role: .error,
                    textContent: payload.markerText,
                    createdAt: Date(),
                    metadata: meta,
                ))
                activities = []
            }

        case .sessionProjectChanged(let payload):
            // Mirror the new binding into the session list so the chip
            // + filter dropdowns refresh. Only append the divider inline
            // if this is the currently-open session — other sessions
            // pick it up via session_history on next resume.
            updateSession(payload.sessionId) { $0.projectId = payload.toProjectId }
            if payload.sessionId == activeSessionId {
                var meta = MessageMetadata()
                meta.fromProjectId = payload.fromProjectId
                meta.toProjectId = payload.toProjectId
                meta.fromProjectName = payload.fromProjectName
                meta.toProjectName = payload.toProjectName
                sessionMessages.append(Message(
                    role: .projectChange,
                    textContent: payload.markerText,
                    createdAt: Date(),
                    metadata: meta,
                ))
            }
            Task { await fetchSessionFacets() }

        case .dateMarker(let payload):
            // Ark fires this when the current user turn's local date
            // differs from the previous turn's — append a subtle
            // divider so the user sees the gap. Only inlined for the
            // active session; other sessions would pick it up on
            // resume if we persisted markers in history, which v1
            // doesn't.
            guard payload.sessionId == activeSessionId else { break }
            var meta = MessageMetadata()
            meta.toDate = payload.toDate
            meta.elapsedDays = payload.elapsedDays
            meta.timezone = payload.timezone
            sessionMessages.append(Message(
                role: .dateMarker,
                textContent: "",
                createdAt: Date(),
                metadata: meta,
            ))

        case .error(let payload):
            print("[Relay] Server error: \(payload.message)")
        }
    }
}
