import Foundation

struct Voice: Codable, Identifiable {
    let id: String
    let name: String
    let description: String
}

@Observable
@MainActor
final class AgentManagementViewModel {
    enum Tab: String, CaseIterable {
        case agents = "Agents"
        case defaults = "Defaults"
        case tts = "TTS"
        case stt = "STT"
        case appearance = "Style"
        case account = "User"
    }

    var selectedTab: Tab = .agents

    // Agent state
    var selectedAgentId: String?
    var isNewAgent = false
    var form: [String: String] = [:]
    var voices: [Voice] = []
    var isLoadingVoices = false
    /// Bumped per voice fetch so a slow, superseded response can't
    /// overwrite the list for the current provider/agent.
    private var voicesGeneration = 0
    var ttsModels: [(id: String, name: String)] = []
    var isSaving = false

    // Platform settings state
    var platform: PlatformSettings?
    var platformForm: [String: String] = [:]
    var isSavingPlatform = false

    // Dirty state tracking
    private var savedForm: [String: String] = [:]
    private var savedPlatformForm: [String: String] = [:]
    var isAgentFormDirty: Bool { form != savedForm }
    var isPlatformFormDirty: Bool { platformForm != savedPlatformForm }

    private let apiClient: APIClient

    init(apiClient: APIClient) {
        self.apiClient = apiClient
    }

    // MARK: - Loading

    func loadPlatformSettings() async {
        do {
            let settings: PlatformSettings = try await apiClient.request("GET", path: "/v1/platform/settings")
            platform = settings

            // Use local provider override if set, otherwise use server provider
            let localProvider = UserDefaults.standard.string(forKey: "stt_local_provider")
            let sttProvider = localProvider ?? settings.sttProvider

            // VAD params come from LocalSttSettings (per-device). If
            // this device has no local value yet, `resolve…` seeds
            // from the server-provided value for a one-time
            // migration.
            let localSilenceDb = LocalSttSettings.resolveSilenceThresholdDb(
                serverFallback: settings.sttSilenceThresholdDb,
            )
            let localSilenceMs = LocalSttSettings.resolveSilenceTimeoutMs(
                serverFallback: settings.sttSilenceTimeoutMs,
            )
            let localMinDur = LocalSttSettings.resolveMinDurationMs(
                serverFallback: settings.sttMinDurationMs,
            )
            let localAttack = LocalSttSettings.resolveAttackDebounceMs(
                serverFallback: settings.sttAttackDebounceMs,
            )
            platformForm = [
                "stt_provider": sttProvider,
                "stt_api_key": settings.sttApiKey ?? "",
                "stt_silence_threshold_db": String(localSilenceDb),
                "stt_silence_timeout_ms": String(localSilenceMs),
                "stt_min_duration_ms": String(localMinDur),
                "stt_no_speech_threshold": String(settings.sttNoSpeechThreshold),
                "stt_attack_debounce_ms": String(localAttack),
                "stt_flux_eot_threshold": String(LocalSttSettings.fluxEotThreshold),
                "stt_flux_eot_timeout_ms": String(LocalSttSettings.fluxEotTimeoutMs),
                "voice_mode_instructions": settings.voiceModeInstructions,
            ]
            savedPlatformForm = platformForm
        } catch {
            print("[AgentMgmt] Failed to load platform settings: \(error)")
        }
    }

    func selectAgent(_ agent: Agent) {
        isNewAgent = false
        selectedAgentId = agent.agentId
        form = [
            "name": agent.name,
            "persona_prompt": agent.personaPrompt,
            "llm_provider": agent.llmProvider,
            "llm_model": agent.llmModel,
            "llm_base_url": agent.llmBaseUrl ?? "",
            "llm_api_key": agent.llmApiKey ?? "",
            "tts_provider": agent.ttsProvider,
            "tts_api_key": agent.ttsApiKey ?? "",
            "voice_id": agent.voiceId,
            "speed": agent.voiceSettings["speed"]?.stringValue ?? "1.0",
            "model": agent.voiceSettings["model"]?.stringValue ?? "tts-1",
            "base_url": agent.voiceSettings["base_url"]?.stringValue ?? "",
            "model_id": agent.voiceSettings["model_id"]?.stringValue ?? "eleven_multilingual_v2",
            "stability": agent.voiceSettings["stability"]?.stringValue ?? "0.5",
            "similarity_boost": agent.voiceSettings["similarity_boost"]?.stringValue ?? "0.75",
            // Normalised to an integer string: JSON may decode it as a double.
            "expressivity": String(Int(Double(agent.voiceSettings["expressivity"]?.stringValue ?? "0") ?? 0)),
            "routing_text": Self.routingPreset(agent, kind: "text"),
            "routing_voice": Self.routingPreset(agent, kind: "voice"),
        ]
        savedForm = form
    }

    func startNewAgent() {
        isNewAgent = true
        selectedAgentId = nil
        form = [
            "name": "",
            "persona_prompt": "",
            "llm_provider": "openai",
            "llm_model": "gpt-4o-mini",
            "llm_base_url": "",
            "llm_api_key": "",
            "tts_provider": "none",
            "tts_api_key": "",
            "voice_id": "",
            "speed": "1",
            "model": "tts-1",
            "base_url": "",
            "model_id": "eleven_multilingual_v2",
            "stability": "0.5",
            "similarity_boost": "0.75",
            "expressivity": "0",
            "routing_text": Self.routingFallback["text"]!,
            "routing_voice": Self.routingFallback["voice"]!,
        ]
        savedForm = form
    }

    // MARK: - TTS Models

    func fetchTtsModels() async {
        let provider = form["tts_provider"] ?? "none"
        guard provider == "openai" else {
            ttsModels = []
            return
        }

        var params: [String] = []
        let apiKey = form["tts_api_key"] ?? ""
        let isRealKey = !apiKey.isEmpty && !apiKey.contains("\u{2022}")
        if isRealKey, let encoded = apiKey.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            params.append("api_key=\(encoded)")
        }
        if let baseUrl = form["base_url"], !baseUrl.isEmpty, let encoded = baseUrl.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            params.append("base_url=\(encoded)")
        }
        let qs = params.isEmpty ? "" : "?\(params.joined(separator: "&"))"

        do {
            struct TtsModel: Codable {
                let id: String
                let name: String
            }
            let fetched: [TtsModel] = try await apiClient.request("GET", path: "/v1/agents/tts/models/\(provider)\(qs)")
            ttsModels = fetched.map { ($0.id, $0.name) }
        } catch {
            ttsModels = []
        }
    }

    // MARK: - Voices

    /// Reload models and voices after the agent, provider, or key changes.
    /// The old voice list is cleared synchronously so it can't be picked
    /// while the new one loads.
    func reloadTtsOptions() async {
        voices = []
        isLoadingVoices = (form["tts_provider"] ?? "none") != "none"
        await fetchTtsModels()
        await fetchVoices()
    }

    func fetchVoices() async {
        voicesGeneration += 1
        let generation = voicesGeneration
        voices = []
        let provider = form["tts_provider"] ?? "none"
        guard provider != "none" else {
            isLoadingVoices = false
            return
        }
        isLoadingVoices = true

        let apiKey = form["tts_api_key"] ?? ""
        let isRealKey = !apiKey.isEmpty && !apiKey.contains("\u{2022}")

        var params: [String] = []
        if isRealKey, let encoded = apiKey.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            params.append("api_key=\(encoded)")
        } else if let aid = selectedAgentId, !isNewAgent {
            // The displayed key is masked, so we can't resend it — but the
            // server can look it up by agent_id and use that as a fallback.
            params.append("agent_id=\(aid)")
        }
        if provider == "elevenlabs", let modelId = form["model_id"], !modelId.isEmpty {
            params.append("model_id=\(modelId)")
        }
        if let baseUrl = form["base_url"], !baseUrl.isEmpty, let encoded = baseUrl.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            params.append("base_url=\(encoded)")
        }
        let qs = params.isEmpty ? "" : "?\(params.joined(separator: "&"))"

        let fetched: [Voice] = (try? await apiClient.request("GET", path: "/v1/agents/tts/voices/\(provider)\(qs)")) ?? []
        guard generation == voicesGeneration else { return }
        voices = fetched
        isLoadingVoices = false
    }

    // MARK: - Save Agent

    func saveAgent(agents: [Agent]) async throws -> String? {
        isSaving = true
        defer { isSaving = false }

        let voiceSettings = buildVoiceSettings()

        if isNewAgent {
            let body: [String: AnyCodableValue] = [
                "name": .string(form["name"] ?? ""),
                "persona_prompt": .string(form["persona_prompt"] ?? ""),
                "llm_provider": .string(form["llm_provider"] ?? "openai"),
                "llm_model": .string(form["llm_model"] ?? ""),
                "llm_base_url": form["llm_base_url"]?.isEmpty == false ? .string(form["llm_base_url"]!) : .null,
                "llm_api_key": form["llm_api_key"]?.isEmpty == false ? .string(form["llm_api_key"]!) : .null,
                "tts_provider": .string(form["tts_provider"] ?? "none"),
                "tts_api_key": form["tts_api_key"]?.isEmpty == false ? .string(form["tts_api_key"]!) : .null,
                "voice_id": .string(form["voice_id"] ?? ""),
                "voice_settings": .dict(voiceSettings),
                "llm_routing": .dict(buildRouting(selected: nil)),
            ]
            let created: Agent = try await apiClient.request("POST", path: "/v1/agents", body: AgentUpdateBody(values: body))
            isNewAgent = false
            selectedAgentId = created.agentId
            savedForm = form
            return created.agentId
        } else if let agentId = selectedAgentId {
            let selected = agents.first { $0.agentId == agentId }
            var body: [String: AnyCodableValue] = [
                "persona_prompt": .string(form["persona_prompt"] ?? ""),
                "llm_provider": .string(form["llm_provider"] ?? "openai"),
                "llm_model": .string(form["llm_model"] ?? ""),
                "llm_base_url": .string(form["llm_base_url"] ?? ""),
                "tts_provider": .string(form["tts_provider"] ?? "none"),
                "voice_id": .string(form["voice_id"] ?? ""),
                "voice_settings": .dict(voiceSettings),
            ]

            // Routing only exists for OpenRouter, and isn't applied to the
            // operator's routing calls, so don't touch it otherwise.
            if isOpenRouter, selected?.isOperator != true {
                body["llm_routing"] = .dict(buildRouting(selected: selected))
            }
            if let selected, !selected.isOperator, form["name"] != selected.name {
                body["name"] = .string(form["name"] ?? "")
            }
            if form["llm_api_key"] != (selected?.llmApiKey ?? "") {
                body["llm_api_key"] = .string(form["llm_api_key"] ?? "")
            }
            if form["tts_api_key"] != (selected?.ttsApiKey ?? "") {
                body["tts_api_key"] = .string(form["tts_api_key"] ?? "")
            }

            let _: Agent = try await apiClient.request("PATCH", path: "/v1/agents/\(agentId)/config", body: AgentUpdateBody(values: body))
            savedForm = form
            return agentId
        }

        return nil
    }

    // MARK: - Delete Agent

    func deleteAgent(_ agentId: String) async throws {
        try await apiClient.delete(path: "/v1/agents/\(agentId)")
    }

    // MARK: - Health Check

    func checkAgentHealth(_ agentId: String) async -> Agent? {
        do {
            let updated: Agent = try await apiClient.request("POST", path: "/v1/agents/\(agentId)/health-check")
            return updated
        } catch {
            print("[AgentMgmt] Health check failed: \(error)")
            return nil
        }
    }

    // MARK: - Reorder Agents

    func reorderAgents(ids: [String]) async {
        struct ReorderBody: Encodable {
            let agent_ids: [String]
        }
        do {
            let _: [Agent] = try await apiClient.request("PUT", path: "/v1/agents/reorder", body: ReorderBody(agent_ids: ids))
        } catch {
            print("[AgentMgmt] Failed to reorder agents: \(error)")
        }
    }

    // MARK: - Save Platform Settings

    /// STT choices stored on this device rather than on the server.
    static let deviceSttProviders: Set<String> = ["apple", "deepgram-flux"]

    func savePlatformSettings() async throws {
        isSavingPlatform = true
        defer { isSavingPlatform = false }

        let selectedProvider = platformForm["stt_provider"] ?? "openai"
        // Per-device choices (Apple on-device, Deepgram Flux streaming)
        // live in UserDefaults; the server keeps its own provider for
        // other clients.
        let isLocalStt = Self.deviceSttProviders.contains(selectedProvider)

        if isLocalStt {
            UserDefaults.standard.set(selectedProvider, forKey: "stt_local_provider")
        } else {
            UserDefaults.standard.removeObject(forKey: "stt_local_provider")
        }

        var body: [String: AnyCodableValue] = [:]

        // Don't send "apple" to server — it's iOS-only
        if !isLocalStt, let provider = platformForm["stt_provider"] {
            body["stt_provider"] = .string(provider)
        }
        if !isLocalStt, platformForm["stt_api_key"] != (platform?.sttApiKey ?? "") {
            body["stt_api_key"] = .string(platformForm["stt_api_key"] ?? "")
        }
        // VAD params are per-device — write to LocalSttSettings, not
        // the server. See LocalSttSettings doc comment.
        LocalSttSettings.setSilenceThresholdDb(
            Double(platformForm["stt_silence_threshold_db"] ?? "-35") ?? -35,
        )
        LocalSttSettings.setSilenceTimeoutMs(
            Int(Double(platformForm["stt_silence_timeout_ms"] ?? "500") ?? 500),
        )
        LocalSttSettings.setMinDurationMs(
            Int(Double(platformForm["stt_min_duration_ms"] ?? "400") ?? 400),
        )
        LocalSttSettings.setAttackDebounceMs(
            Int(Double(platformForm["stt_attack_debounce_ms"] ?? "300") ?? 300),
        )
        LocalSttSettings.setFluxEotThreshold(
            Double(platformForm["stt_flux_eot_threshold"] ?? "") ?? LocalSttSettings.defaultFluxEotThreshold,
        )
        LocalSttSettings.setFluxEotTimeoutMs(
            Int(Double(platformForm["stt_flux_eot_timeout_ms"] ?? "") ?? Double(LocalSttSettings.defaultFluxEotTimeoutMs)),
        )
        // Server-side STT confidence filter remains shared.
        body["stt_no_speech_threshold"] = .double(Double(platformForm["stt_no_speech_threshold"] ?? "0.5") ?? 0.5)

        if let instructions = platformForm["voice_mode_instructions"] {
            body["voice_mode_instructions"] = .string(instructions)
        }

        let updated: PlatformSettings = try await apiClient.request("PATCH", path: "/v1/platform/settings", body: AgentUpdateBody(values: body))
        platform = updated
        platformForm["stt_api_key"] = updated.sttApiKey ?? ""
        // VAD values stay as whatever the user just entered —
        // they're saved locally above; don't overwrite with the
        // server's stale copy.
        platformForm["stt_no_speech_threshold"] = String(updated.sttNoSpeechThreshold)
        platformForm["voice_mode_instructions"] = updated.voiceModeInstructions
        savedPlatformForm = platformForm
    }

    // MARK: - OpenRouter Routing

    /// Each preset maps to a `provider.sort`; "default" sends nothing, and
    /// "custom" marks a saved body the presets can't express (kept as-is).
    static let routingSorts: Set<String> = ["price", "latency", "throughput"]
    /// The server's choice when an agent has never saved one.
    static let routingFallback = ["text": "default", "voice": "latency"]

    var isOpenRouter: Bool {
        form["llm_provider"] == "openai" && (form["llm_base_url"] ?? "").contains("openrouter.ai")
    }

    static func routingPreset(_ agent: Agent, kind: String) -> String {
        guard let saved = agent.llmRouting[kind] else { return routingFallback[kind]! }
        guard case .dict(let body) = saved, !body.isEmpty else { return "default" }
        if body.count == 1, case .dict(let provider)? = body["provider"], provider.count == 1,
           case .string(let sort)? = provider["sort"], routingSorts.contains(sort) {
            return sort
        }
        return "custom"
    }

    private func buildRouting(selected: Agent?) -> [String: AnyCodableValue] {
        var out: [String: AnyCodableValue] = [:]
        for kind in ["text", "voice"] {
            switch form["routing_\(kind)"] ?? Self.routingFallback[kind]! {
            case "custom":
                if let kept = selected?.llmRouting[kind] { out[kind] = kept }
            case "default":
                out[kind] = .dict([:])
            case let sort:
                out[kind] = .dict(["provider": .dict(["sort": .string(sort)])])
            }
        }
        return out
    }

    // MARK: - Helpers

    private func buildVoiceSettings() -> [String: AnyCodableValue] {
        let provider = form["tts_provider"] ?? "none"
        switch provider {
        case "openai":
            var settings: [String: AnyCodableValue] = [
                "speed": .double(Double(form["speed"] ?? "1") ?? 1.0),
                "model": .string(form["model"] ?? "tts-1"),
            ]
            if let baseUrl = form["base_url"], !baseUrl.isEmpty {
                settings["base_url"] = .string(baseUrl)
            }
            return settings
        case "elevenlabs":
            return [
                "stability": .double(Double(form["stability"] ?? "0.5") ?? 0.5),
                "similarity_boost": .double(Double(form["similarity_boost"] ?? "0.75") ?? 0.75),
                "model_id": .string(form["model_id"] ?? "eleven_multilingual_v2"),
            ]
        case "deepgram" where (form["voice_id"] ?? "").hasPrefix("flux-"):
            return ["expressivity": .int(Int(form["expressivity"] ?? "0") ?? 0)]
        default:
            return [:]
        }
    }
}
