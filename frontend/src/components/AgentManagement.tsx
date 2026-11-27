import { useEffect, useState } from "react";
import type { Agent, PlatformSettings, RoutingKind } from "../types";
import {
  useProviderSchemas,
  findSchema,
  invalidateProviderSchemas,
  type ProviderDefaultsGroup,
} from "../providerSchemas";
import { apiFetch } from "../api";
import {
  DEFAULT_FLUX_EOT_THRESHOLD, DEFAULT_FLUX_EOT_TIMEOUT_MS, FluxSttSettings,
  LocalSttSettings, getLocalSttProvider, setLocalSttProvider,
} from "../utils/localSttSettings";

/** `client_only` STT providers the web client implements itself
 *  (the rest, e.g. Apple on-device, are iOS-only). */
const WEB_CLIENT_STT = new Set(["deepgram-flux"]);
import { type ThemeName, getStoredTheme, applyTheme } from "../theme";

interface Voice {
  id: string;
  name: string;
  description: string;
}

interface Props {
  agents: Agent[];
  onClose: () => void;
  onAgentsChanged: () => void;
}

type Tab = "agents" | "defaults" | "stt" | "appearance";

// OpenRouter routing presets. Each maps to a `provider.sort`; "default"
// sends nothing, and "custom" marks a saved body the presets can't express
// (kept as-is on save).
const ROUTING_SORTS = ["price", "latency", "throughput"];
// The server's choice when an agent has never saved one, per kind of turn.
const ROUTING_FALLBACK: Record<RoutingKind, string> = { text: "default", voice: "latency" };

function routingPreset(agent: Agent | undefined, kind: RoutingKind): string {
  const body = agent?.llm_routing?.[kind];
  if (body === undefined) return ROUTING_FALLBACK[kind];
  if (body === null || Object.keys(body).length === 0) return "default";
  const provider = body.provider as Record<string, unknown> | undefined;
  const onlySort = Object.keys(body).length === 1 && provider
    && Object.keys(provider).length === 1 && ROUTING_SORTS.includes(provider.sort as string);
  return onlySort ? (provider.sort as string) : "custom";
}

function isOpenRouter(form: Record<string, string | null>): boolean {
  return form.llm_provider === "openai" && (form.llm_base_url ?? "").includes("openrouter.ai");
}

export function AgentManagement({ agents, onClose, onAgentsChanged }: Props) {
  const [tab, setTab] = useState<Tab>("agents");
  const [currentTheme, setCurrentTheme] = useState<ThemeName>(getStoredTheme());
  const schemas = useProviderSchemas();

  // ── Agent state ──
  const sorted = [...agents].sort((a, b) => {
    if (a.is_operator) return -1;
    if (b.is_operator) return 1;
    return a.sort_order - b.sort_order || a.name.localeCompare(b.name);
  });

  const nonOperator = sorted.filter((a) => !a.is_operator);
  const [dragId, setDragId] = useState<string | null>(null);

  const handleDrop = async (targetId: string) => {
    if (!dragId || dragId === targetId) return;
    const fromIdx = nonOperator.findIndex((a) => a.agent_id === dragId);
    const toIdx = nonOperator.findIndex((a) => a.agent_id === targetId);
    if (fromIdx < 0 || toIdx < 0) return;
    const reordered = [...nonOperator];
    const [moved] = reordered.splice(fromIdx, 1);
    reordered.splice(toIdx, 0, moved);
    setDragId(null);
    await apiFetch("/v1/agents/reorder", {
      method: "PUT",
      body: JSON.stringify({ agent_ids: reordered.map((a) => a.agent_id) }),
    });
    onAgentsChanged();
  };

  const [selectedId, setSelectedId] = useState<string | null>(
    sorted[0]?.agent_id ?? null
  );
  const [isNew, setIsNew] = useState(false);
  const [form, setForm] = useState<Record<string, string | null>>({});
  const [saving, setSaving] = useState(false);
  const [deleting, setDeleting] = useState(false);
  const [confirmDelete, setConfirmDelete] = useState(false);
  const [voices, setVoices] = useState<Voice[]>([]);
  const [voicesLoading, setVoicesLoading] = useState(false);

  // ── Platform settings state ──
  const [platform, setPlatform] = useState<PlatformSettings | null>(null);
  const [platformForm, setPlatformForm] = useState<Record<string, string>>({});
  const [savingPlatform, setSavingPlatform] = useState(false);

  const selected = isNew ? null : agents.find((a) => a.agent_id === selectedId);

  // Load platform settings
  useEffect(() => {
    apiFetch(`/v1/platform/settings`)
      .then((r) => r.json())
      .then((data: PlatformSettings) => {
        setPlatform(data);
        // VAD params are per-device (see LocalSttSettings). If this
        // browser profile has no local value yet, `resolve…` seeds
        // from the server-provided value for one-time migration.
        const silenceDb = LocalSttSettings.resolveSilenceThresholdDb(
          data.stt_silence_threshold_db,
        );
        const silenceMs = LocalSttSettings.resolveSilenceTimeoutMs(
          data.stt_silence_timeout_ms,
        );
        const minDur = LocalSttSettings.resolveMinDurationMs(
          data.stt_min_duration_ms,
        );
        const attack = LocalSttSettings.resolveAttackDebounceMs(
          data.stt_attack_debounce_ms,
        );
        // If this browser has opted into local Whisper, surface it
        // as the selected provider in the dropdown — otherwise show
        // whatever the server has configured.
        const localProvider = getLocalSttProvider();
        setPlatformForm({
          stt_provider: localProvider === "whisper"
            ? "whisper-web"
            : localProvider === "deepgram-flux" ? "deepgram-flux" : data.stt_provider,
          stt_api_key: data.stt_api_key ?? "",
          stt_silence_threshold_db: String(silenceDb),
          stt_silence_timeout_ms: String(silenceMs),
          stt_min_duration_ms: String(minDur),
          stt_attack_debounce_ms: String(attack),
          stt_no_speech_threshold: String(data.stt_no_speech_threshold),
          stt_flux_eot_threshold: String(FluxSttSettings.getEotThreshold()),
          stt_flux_eot_timeout_ms: String(FluxSttSettings.getEotTimeoutMs()),
        });
      })
      .catch(console.error);
  }, []);

  // When selection changes, reset form
  useEffect(() => {
    if (isNew) {
      setForm({
        name: "",
        persona_prompt: "",
        llm_provider: "openai",
        llm_model: "gpt-4o-mini",
        llm_base_url: "",
        llm_api_key: "",
        tts_provider: "none",
        tts_api_key: "",
        voice_id: "",
        speed: "1",
        model: "tts-1",
        model_id: "eleven_multilingual_v2",
        stability: "0.5",
        similarity_boost: "0.75",
        expressivity: "0",
        routing_text: ROUTING_FALLBACK.text,
        routing_voice: ROUTING_FALLBACK.voice,
      });
    } else if (selected) {
      setForm({
        name: selected.name,
        persona_prompt: selected.persona_prompt,
        llm_provider: selected.llm_provider,
        llm_model: selected.llm_model,
        llm_base_url: selected.llm_base_url ?? "",
        llm_api_key: selected.llm_api_key ?? "",
        tts_provider: selected.tts_provider,
        tts_api_key: selected.tts_api_key ?? "",
        voice_id: selected.voice_id,
        speed: String(selected.voice_settings?.speed ?? 1),
        model: String(selected.voice_settings?.model ?? "tts-1"),
        base_url: String(selected.voice_settings?.base_url ?? ""),
        model_id: String(selected.voice_settings?.model_id ?? "eleven_multilingual_v2"),
        stability: String(selected.voice_settings?.stability ?? 0.5),
        similarity_boost: String(selected.voice_settings?.similarity_boost ?? 0.75),
        expressivity: String(selected.voice_settings?.expressivity ?? 0),
        routing_text: routingPreset(selected, "text"),
        routing_voice: routingPreset(selected, "voice"),
      });
    }
    setConfirmDelete(false);
  }, [selectedId, isNew, selected?.agent_id]);

  const [ttsModels, setTtsModels] = useState<{ id: string; name: string }[]>([]);

  // Fetch TTS models when provider, API key, or base URL changes
  const ttsProvider = form.tts_provider ?? "none";
  const ttsFormKey = form.tts_api_key ?? "";
  const ttsModelId = form.model_id ?? "";
  const ttsBaseUrl = form.base_url ?? "";
  useEffect(() => {
    if (ttsProvider !== "openai") {
      setTtsModels([]);
      return;
    }
    const timer = setTimeout(() => {
      const isRealKey = ttsFormKey && !ttsFormKey.includes("••");
      const params = new URLSearchParams();
      if (isRealKey) params.set("api_key", ttsFormKey);
      if (ttsBaseUrl) params.set("base_url", ttsBaseUrl);
      const qs = params.size ? `?${params.toString()}` : "";
      apiFetch(`/v1/agents/tts/models/${ttsProvider}${qs}`)
        .then((r) => r.json())
        .then((data: { id: string; name: string }[]) => setTtsModels(data))
        .catch(() => setTtsModels([]));
    }, 500);
    return () => clearTimeout(timer);
  }, [ttsProvider, ttsFormKey, ttsBaseUrl]);


  // Fetch voices when TTS provider, API key, or model changes
  useEffect(() => {
    // Drop the previous provider/agent's list right away so it can't be
    // picked while the new one loads.
    setVoices([]);
    if (ttsProvider === "none") {
      setVoicesLoading(false);
      return;
    }
    setVoicesLoading(true);
    let cancelled = false;
    // Pass the agent's per-agent key if it's a real key (not masked "••••…")
    const isRealKey = ttsFormKey && !ttsFormKey.includes("\u2022");
    const params = new URLSearchParams();
    if (isRealKey) {
      params.set("api_key", ttsFormKey);
    } else if (selectedId && !isNew) {
      // The displayed key is masked, so we can't resend it \u2014 but the server
      // can look it up by agent_id and use that as a fallback.
      params.set("agent_id", selectedId);
    }
    if (ttsProvider === "elevenlabs" && ttsModelId) params.set("model_id", ttsModelId);
    if (ttsBaseUrl) params.set("base_url", ttsBaseUrl);
    const qs = params.size ? `?${params.toString()}` : "";
    const timer = setTimeout(() => {
      apiFetch(`/v1/agents/tts/voices/${ttsProvider}${qs}`)
        .then((r) => r.json())
        .then((data: Voice[]) => { if (!cancelled) setVoices(data); })
        .catch(() => { if (!cancelled) setVoices([]); })
        .finally(() => { if (!cancelled) setVoicesLoading(false); });
    }, 300);
    return () => {
      cancelled = true;
      clearTimeout(timer);
    };
  }, [ttsProvider, ttsFormKey, ttsModelId, selectedId, isNew]);

  const setField = (key: string, value: string) =>
    setForm((f) => ({ ...f, [key]: value }));

  // ── Save agent ──
  const handleSave = async () => {
    setSaving(true);
    try {
      const buildVoiceSettings = (): Record<string, unknown> => {
        const provider = form.tts_provider || "none";
        if (provider === "openai") {
          const settings: Record<string, unknown> = { speed: parseFloat(form.speed || "1"), model: form.model || "tts-1" };
          if (form.base_url) settings.base_url = form.base_url;
          return settings;
        }
        if (provider === "elevenlabs") {
          return {
            stability: parseFloat(form.stability || "0.5"),
            similarity_boost: parseFloat(form.similarity_boost || "0.75"),
            model_id: form.model_id || "eleven_multilingual_v2",
          };
        }
        if (provider === "deepgram" && (form.voice_id ?? "").startsWith("flux-")) {
          return { expressivity: parseInt(form.expressivity || "0", 10) };
        }
        return {};
      };

      const buildRouting = (): Agent["llm_routing"] => {
        const out: Agent["llm_routing"] = {};
        for (const kind of ["text", "voice"] as RoutingKind[]) {
          const preset = form[`routing_${kind}`] ?? ROUTING_FALLBACK[kind];
          if (preset === "custom") {
            const kept = selected?.llm_routing?.[kind];
            if (kept !== undefined) out[kind] = kept;
          } else {
            out[kind] = preset === "default" ? {} : { provider: { sort: preset } };
          }
        }
        return out;
      };

      if (isNew) {
        const body: Record<string, unknown> = {
          name: form.name,
          persona_prompt: form.persona_prompt ?? "",
          llm_provider: form.llm_provider,
          llm_model: form.llm_model,
          llm_base_url: form.llm_base_url || null,
          llm_api_key: form.llm_api_key || null,
          tts_provider: form.tts_provider || "none",
          tts_api_key: form.tts_api_key || null,
          voice_id: form.voice_id || "",
          voice_settings: buildVoiceSettings(),
          llm_routing: buildRouting(),
        };
        const res = await apiFetch(`/v1/agents`, {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify(body),
        });
        if (!res.ok) throw new Error(await res.text());
        const created: Agent = await res.json();
        setIsNew(false);
        setSelectedId(created.agent_id);
      } else if (selected) {
        const body: Record<string, unknown> = {
          persona_prompt: form.persona_prompt,
          llm_provider: form.llm_provider,
          llm_model: form.llm_model,
          llm_base_url: form.llm_base_url || "",
          tts_provider: form.tts_provider || "none",
          voice_id: form.voice_id || "",
          voice_settings: buildVoiceSettings(),
        };
        // Routing only exists for OpenRouter, and isn't applied to the
        // operator's routing calls, so don't touch it otherwise.
        if (isOpenRouter(form) && !selected.is_operator) {
          body.llm_routing = buildRouting();
        }
        if (!selected.is_operator && form.name !== selected.name) {
          body.name = form.name;
        }
        // API keys: send only if changed from the masked original.
        // Empty string clears the key (falls back to platform default).
        if (form.llm_api_key !== (selected.llm_api_key ?? "")) {
          body.llm_api_key = form.llm_api_key;
        }
        if (form.tts_api_key !== (selected.tts_api_key ?? "")) {
          body.tts_api_key = form.tts_api_key;
        }

        const res = await apiFetch(`/v1/agents/${selected.agent_id}/config`, {
          method: "PATCH",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify(body),
        });
        if (!res.ok) throw new Error(await res.text());
      }
      onAgentsChanged();
    } catch (err) {
      console.error("Save failed:", err);
    } finally {
      setSaving(false);
    }
  };

  // ── Delete agent ──
  const handleDelete = async () => {
    if (!selected || selected.is_operator) return;
    if (!confirmDelete) {
      setConfirmDelete(true);
      return;
    }
    setDeleting(true);
    try {
      const res = await apiFetch(`/v1/agents/${selected.agent_id}`, {
        method: "DELETE",
      });
      if (!res.ok) throw new Error(await res.text());
      setSelectedId(sorted[0]?.agent_id ?? null);
      onAgentsChanged();
    } catch (err) {
      console.error("Delete failed:", err);
    } finally {
      setDeleting(false);
      setConfirmDelete(false);
    }
  };

  // ── Save platform settings ──
  const handleSavePlatform = async () => {
    setSavingPlatform(true);
    try {
      const body: Record<string, unknown> = {};
      // On-device Whisper (`whisper-web`) is client-only — never
      // sent to the server. Instead we flip the per-device
      // `stt_local_provider` flag; the live-mode flow checks that
      // flag at segment time to decide local vs cloud routing.
      const selectedProvider = platformForm.stt_provider ?? "openai";
      const isLocalWhisper = selectedProvider === "whisper-web";
      const isFlux = selectedProvider === "deepgram-flux";
      // Deepgram Flux streaming is a per-device choice too (it uses the
      // Deepgram TTS key; nothing to save on the server).
      if (isLocalWhisper) {
        setLocalSttProvider("whisper");
      } else if (isFlux) {
        setLocalSttProvider("deepgram-flux");
      } else {
        setLocalSttProvider(null);
        if (platformForm.stt_provider) body.stt_provider = platformForm.stt_provider;
      }
      // Send API key only if changed from the masked original; empty string clears.
      if (!isLocalWhisper && !isFlux && platformForm.stt_api_key !== (platform?.stt_api_key ?? "")) {
        body.stt_api_key = platformForm.stt_api_key;
      }
      // VAD params are per-device — write to LocalSttSettings, not
      // the server. See localSttSettings.ts doc comment.
      LocalSttSettings.setSilenceThresholdDb(
        parseFloat(platformForm.stt_silence_threshold_db || "-35"),
      );
      LocalSttSettings.setSilenceTimeoutMs(
        parseInt(platformForm.stt_silence_timeout_ms || "500"),
      );
      LocalSttSettings.setMinDurationMs(
        parseInt(platformForm.stt_min_duration_ms || "400"),
      );
      LocalSttSettings.setAttackDebounceMs(
        parseInt(platformForm.stt_attack_debounce_ms || "300"),
      );
      FluxSttSettings.setEotThreshold(
        parseFloat(platformForm.stt_flux_eot_threshold || String(DEFAULT_FLUX_EOT_THRESHOLD)),
      );
      FluxSttSettings.setEotTimeoutMs(
        parseInt(platformForm.stt_flux_eot_timeout_ms || String(DEFAULT_FLUX_EOT_TIMEOUT_MS)),
      );
      body.stt_no_speech_threshold = parseFloat(platformForm.stt_no_speech_threshold || "0.5");
      const res = await apiFetch(`/v1/platform/settings`, {
        method: "PATCH",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(body),
      });
      if (!res.ok) throw new Error(await res.text());
      const updated: PlatformSettings = await res.json();
      setPlatform(updated);
      // VAD values stay as whatever the user just entered — they're
      // saved locally above; don't overwrite with the server's
      // stale copy.
      setPlatformForm((f) => ({
        ...f,
        stt_api_key: updated.stt_api_key ?? "",
        stt_no_speech_threshold: String(updated.stt_no_speech_threshold),
      }));
    } catch (err) {
      console.error("Platform settings save failed:", err);
    } finally {
      setSavingPlatform(false);
    }
  };

  const llmSchema = findSchema(schemas?.llm, form.llm_provider ?? "openai");
  const ttsSchema = findSchema(schemas?.tts, form.tts_provider ?? "none");

  return (
    <div className="fixed inset-0 z-50 bg-gray-950/90 flex items-start justify-center pt-12">
      <div className="bg-gray-900 rounded-xl border border-gray-800 w-full max-w-4xl max-h-[90vh] flex flex-col modal-panel">
        {/* Header with tabs */}
        <div className="flex items-center justify-between px-6 py-4 border-b border-gray-800">
          <div className="flex items-center gap-6">
            <h2 className="text-lg font-semibold">Settings</h2>
            <div className="flex gap-1">
              <button
                onClick={() => setTab("agents")}
                className={`px-3 py-1.5 rounded-md text-sm font-medium transition-colors ${
                  tab === "agents"
                    ? "bg-gray-800 text-white"
                    : "text-gray-400 hover:text-gray-300"
                }`}
              >
                Agents
              </button>
              <button
                onClick={() => setTab("defaults")}
                className={`px-3 py-1.5 rounded-md text-sm font-medium transition-colors ${
                  tab === "defaults"
                    ? "bg-gray-800 text-white"
                    : "text-gray-400 hover:text-gray-300"
                }`}
              >
                Provider Defaults
              </button>
              <button
                onClick={() => setTab("stt")}
                className={`px-3 py-1.5 rounded-md text-sm font-medium transition-colors ${
                  tab === "stt"
                    ? "bg-gray-800 text-white"
                    : "text-gray-400 hover:text-gray-300"
                }`}
              >
                Speech to Text
              </button>
              <button
                onClick={() => setTab("appearance")}
                className={`px-3 py-1.5 rounded-md text-sm font-medium transition-colors ${
                  tab === "appearance"
                    ? "bg-gray-800 text-white"
                    : "text-gray-400 hover:text-gray-300"
                }`}
              >
                Appearance
              </button>
            </div>
          </div>
          <button onClick={onClose} className="text-gray-500 hover:text-gray-300 text-xl">
            &times;
          </button>
        </div>

        {/* ════════ Agents Tab ════════ */}
        {tab === "agents" && (
          <div className="flex flex-1 min-h-0">
            {/* Left panel — agent list */}
            <div className="w-56 border-r border-gray-800 flex flex-col p-3 gap-1 overflow-y-auto">
              {sorted.map((a) => (
                <div
                  key={a.agent_id}
                  draggable={!a.is_operator}
                  onDragStart={() => setDragId(a.agent_id)}
                  onDragEnd={() => setDragId(null)}
                  onDragOver={(e) => { if (!a.is_operator) e.preventDefault(); }}
                  onDrop={() => { if (!a.is_operator) handleDrop(a.agent_id); }}
                  className={`flex items-center gap-2 px-3 py-2 rounded-lg text-sm transition-colors cursor-pointer ${
                    !isNew && selectedId === a.agent_id
                      ? "bg-gray-800 text-white"
                      : "text-gray-400 hover:bg-gray-800/50"
                  } ${dragId === a.agent_id ? "opacity-40" : ""}`}
                  onClick={() => { setIsNew(false); setSelectedId(a.agent_id); }}
                >
                  {!a.is_operator && (
                    <span className="text-gray-600 cursor-grab active:cursor-grabbing select-none" title="Drag to reorder">
                      ⠿
                    </span>
                  )}
                  <span
                    className={`w-2 h-2 rounded-full flex-shrink-0 status-dot ${
                      a.status === "healthy"
                        ? "bg-green-500"
                        : a.status === "error"
                        ? "bg-red-500"
                        : "bg-blue-500"
                    }`}
                  />
                  <span className="truncate">
                    {a.is_operator && <span className="mr-1 text-xs">&#128274;</span>}
                    {a.name}
                  </span>
                </div>
              ))}
              <button
                onClick={() => { setIsNew(true); setSelectedId(null); }}
                className={`text-left px-3 py-2 rounded-lg text-sm transition-colors ${
                  isNew ? "bg-blue-900/50 text-blue-300" : "text-blue-500 hover:bg-gray-800/50"
                }`}
              >
                + New Agent
              </button>
            </div>

            {/* Right panel — edit form */}
            <div className="flex-1 overflow-y-auto p-6 space-y-6">
              {/* Name */}
              <div>
                <label className="block text-xs text-gray-500 mb-1">Name</label>
                <input
                  value={form.name ?? ""}
                  onChange={(e) => setField("name", e.target.value)}
                  disabled={selected?.is_operator}
                  className="w-full bg-gray-800 rounded-lg px-3 py-2 text-sm outline-none
                             disabled:opacity-50 disabled:cursor-not-allowed"
                  placeholder="Agent name"
                />
              </div>

              {/* Health check */}
              {selected && (
                <div className="flex items-center gap-2 text-xs">
                  <span
                    className={`w-2 h-2 rounded-full status-dot ${
                      selected.status === "healthy"
                        ? "bg-green-500"
                        : selected.status === "error"
                        ? "bg-red-500"
                        : "bg-blue-500"
                    }`}
                  />
                  <span className="text-gray-400">
                    {selected.status === "healthy"
                      ? "Healthy"
                      : selected.status === "error"
                      ? selected.status_message || "Error"
                      : "Not checked"}
                  </span>
                  <button
                    onClick={async () => {
                      const res = await apiFetch(`/v1/agents/${selected.agent_id}/health-check`, { method: "POST" });
                      if (res.ok) onAgentsChanged();
                    }}
                    className="text-blue-400 hover:text-blue-300 ml-1"
                  >
                    Check now
                  </button>
                </div>
              )}

              {/* ── LLM Section ── */}
              <fieldset className="space-y-3">
                <legend className="text-xs font-semibold text-gray-500 uppercase tracking-wider">
                  LLM Provider
                </legend>
                <select
                  value={form.llm_provider ?? "openai"}
                  onChange={(e) => setField("llm_provider", e.target.value)}
                  className="w-full bg-gray-800 rounded-lg px-3 py-2 text-sm outline-none"
                >
                  {(schemas?.llm ?? []).map((p) => (
                    <option key={p.id} value={p.id}>{p.label}</option>
                  ))}
                </select>
                {llmSchema?.fields.map((field) => (
                  <AgentField
                    key={field.key}
                    field={field}
                    value={form[field.key] ?? ""}
                    onChange={(v) => setField(field.key, v)}
                  />
                ))}
                {/* OpenRouter picks which host serves the model on each
                    call; voice turns default to the fastest first token. */}
                {isOpenRouter(form) && !selected?.is_operator && (
                  <div className="grid grid-cols-2 gap-3">
                    {(["text", "voice"] as RoutingKind[]).map((kind) => (
                      <div key={kind}>
                        <label className="block text-xs text-gray-500 mb-1">
                          {kind === "text" ? "Text replies" : "Voice replies"}
                        </label>
                        <select
                          value={form[`routing_${kind}`] ?? ROUTING_FALLBACK[kind]}
                          onChange={(e) => setField(`routing_${kind}`, e.target.value)}
                          className="w-full bg-gray-800 rounded-lg px-3 py-2 text-sm outline-none"
                        >
                          <option value="default">OpenRouter default</option>
                          <option value="price">Cheapest</option>
                          <option value="latency">Fastest response</option>
                          <option value="throughput">Highest throughput</option>
                          {form[`routing_${kind}`] === "custom" && (
                            <option value="custom">Custom</option>
                          )}
                        </select>
                      </div>
                    ))}
                  </div>
                )}
              </fieldset>

              {/* ── TTS Section ── */}
              <fieldset className="space-y-3">
                <legend className="text-xs font-semibold text-gray-500 uppercase tracking-wider">
                  TTS Provider
                </legend>
                <select
                  value={form.tts_provider ?? "none"}
                  onChange={(e) => setField("tts_provider", e.target.value)}
                  className="w-full bg-gray-800 rounded-lg px-3 py-2 text-sm outline-none"
                >
                  {(schemas?.tts ?? []).map((p) => (
                    <option key={p.id} value={p.id}>{p.label}</option>
                  ))}
                </select>
                {ttsSchema?.fields.map((field) => (
                  <AgentField
                    key={field.key}
                    field={field}
                    value={form[field.key] ?? ""}
                    onChange={(v) => setField(field.key, v)}
                  />
                ))}
                {ttsModels.length > 0 && (
                  <div>
                    <label className="block text-xs text-gray-500 mb-1">TTS Model</label>
                    <select
                      value={form.model ?? "tts-1"}
                      onChange={(e) => setField("model", e.target.value)}
                      className="w-full bg-gray-800 rounded-lg px-3 py-2 text-sm outline-none"
                    >
                      {ttsModels.map((m) => (
                        <option key={m.id} value={m.id}>{m.name}</option>
                      ))}
                    </select>
                  </div>
                )}
                {ttsProvider !== "none" && (
                  <div>
                    <label className="block text-xs text-gray-500 mb-1">Voice</label>
                    <select
                      value={form.voice_id ?? ""}
                      onChange={(e) => setField("voice_id", e.target.value)}
                      disabled={voices.length === 0}
                      className={`w-full bg-gray-800 rounded-lg px-3 py-2 text-sm outline-none ${
                        voices.length === 0 ? "opacity-50 cursor-not-allowed" : ""
                      }`}
                    >
                      {voicesLoading ? (
                        <option value="">Loading voices…</option>
                      ) : voices.length === 0 ? (
                        <option value="">No voices available — check API key</option>
                      ) : (
                        <>
                          <option value="">Select voice…</option>
                          {voices.map((v) => (
                            <option key={v.id} value={v.id}>
                              {v.name} — {v.description}
                            </option>
                          ))}
                        </>
                      )}
                    </select>
                  </div>
                )}
                {ttsProvider === "openai" && (
                  <>
                    <div>
                      <label className="flex justify-between text-xs text-gray-500 mb-1">
                        <span>Speed</span>
                        <span>{parseFloat(form.speed || "1").toFixed(2)}</span>
                      </label>
                      <input
                        type="range"
                        min={0.25}
                        max={4.0}
                        step={0.25}
                        value={parseFloat(form.speed || "1")}
                        onChange={(e) => setField("speed", e.target.value)}
                        className="w-full accent-blue-500"
                      />
                    </div>
                  </>
                )}
                {/* Expressivity is a Flux-only (beta) control; Aura
                    voices ignore it, so it only shows for a Flux voice. */}
                {ttsProvider === "deepgram" && (form.voice_id ?? "").startsWith("flux-") && (
                  <div>
                    <label className="block text-xs text-gray-500 mb-1">Expressivity</label>
                    <select
                      value={form.expressivity ?? "0"}
                      onChange={(e) => setField("expressivity", e.target.value)}
                      className="w-full bg-gray-800 rounded-lg px-3 py-2 text-sm outline-none"
                    >
                      <option value="-2">−2 · Calm</option>
                      <option value="-1">−1</option>
                      <option value="0">0 · Voice default</option>
                      <option value="1">+1</option>
                      <option value="2">+2 · Animated</option>
                    </select>
                  </div>
                )}
                {ttsProvider === "elevenlabs" && (
                  <>
                    <div>
                      <label className="block text-xs text-gray-500 mb-1">Model</label>
                      <select
                        value={form.model_id ?? "eleven_multilingual_v2"}
                        onChange={(e) => setField("model_id", e.target.value)}
                        className="w-full bg-gray-800 rounded-lg px-3 py-2 text-sm outline-none"
                      >
                        <option value="eleven_multilingual_v2">Multilingual v2</option>
                        <option value="eleven_turbo_v2_5">Turbo v2.5</option>
                        <option value="eleven_flash_v2_5">Flash v2.5</option>
                      </select>
                    </div>
                    <div>
                      <label className="flex justify-between text-xs text-gray-500 mb-1">
                        <span>Stability</span>
                        <span>{parseFloat(form.stability || "0.5").toFixed(2)}</span>
                      </label>
                      <input
                        type="range"
                        min={0}
                        max={1}
                        step={0.05}
                        value={parseFloat(form.stability || "0.5")}
                        onChange={(e) => setField("stability", e.target.value)}
                        className="w-full accent-blue-500"
                      />
                    </div>
                    <div>
                      <label className="flex justify-between text-xs text-gray-500 mb-1">
                        <span>Similarity Boost</span>
                        <span>{parseFloat(form.similarity_boost || "0.75").toFixed(2)}</span>
                      </label>
                      <input
                        type="range"
                        min={0}
                        max={1}
                        step={0.05}
                        value={parseFloat(form.similarity_boost || "0.75")}
                        onChange={(e) => setField("similarity_boost", e.target.value)}
                        className="w-full accent-blue-500"
                      />
                    </div>
                  </>
                )}
              </fieldset>

              {/* ── Persona ── */}
              <div>
                <label className="block text-xs text-gray-500 mb-1">Persona Prompt</label>
                <textarea
                  value={form.persona_prompt ?? ""}
                  onChange={(e) => setField("persona_prompt", e.target.value)}
                  rows={4}
                  className="w-full bg-gray-800 rounded-lg px-3 py-2 text-sm outline-none resize-y"
                  placeholder="System prompt for this agent…"
                />
              </div>

              {/* ── Actions ── */}
              <div className="flex items-center gap-3 pt-2">
                <button
                  onClick={handleSave}
                  disabled={saving}
                  className="bg-blue-600 hover:bg-blue-500 disabled:opacity-50 rounded-lg px-4 py-2
                             text-sm font-medium transition-colors"
                  style={currentTheme !== "default" ? { backgroundColor: "var(--primary)", color: "var(--bg)" } : undefined}
                >
                  {saving ? "Saving…" : isNew ? "Create Agent" : "Save Changes"}
                </button>
                {selected && !selected.is_operator && (
                  <button
                    onClick={handleDelete}
                    disabled={deleting}
                    className={`rounded-lg px-4 py-2 text-sm font-medium transition-colors ${
                      confirmDelete
                        ? "bg-red-600 hover:bg-red-500"
                        : "bg-gray-700 hover:bg-gray-600 text-red-400"
                    }`}
                  >
                    {deleting
                      ? "Deleting…"
                      : confirmDelete
                      ? "Confirm Delete"
                      : "Delete Agent"}
                  </button>
                )}
              </div>
            </div>
          </div>
        )}

        {/* ════════ Provider Defaults Tab ════════ */}
        {tab === "defaults" && (
          <ProviderDefaultsTab currentTheme={currentTheme} />
        )}

        {/* ════════ Speech to Text Tab ════════ */}
        {tab === "stt" && (
          <div className="flex-1 flex flex-col min-h-0 max-w-2xl">
          <div className="flex-1 overflow-y-auto p-6 space-y-6">
            {/* STT Provider */}
            <fieldset className="space-y-3">
              <legend className="text-xs font-semibold text-gray-500 uppercase tracking-wider">
                Provider
              </legend>
              <select
                value={platformForm.stt_provider ?? "openai"}
                onChange={(e) =>
                  setPlatformForm((f) => ({ ...f, stt_provider: e.target.value }))
                }
                className="w-full bg-gray-800 rounded-lg px-3 py-2 text-sm outline-none"
              >
                {/* Filter out `client_only` providers (e.g. Apple
                    on-device via SFSpeechRecognizer) — those have no
                    web equivalent and selecting them would silently
                    fail. iOS/Catalyst keeps showing them because
                    they intercept audio locally before it hits the
                    WS. */}
                {(schemas?.stt ?? [])
                  .filter((p) => !p.client_only || WEB_CLIENT_STT.has(p.id))
                  .map((p) => (
                    <option key={p.id} value={p.id}>{p.label}</option>
                  ))}
                {/* Web-only on-device option. Lives in this
                    component rather than the backend-driven schema
                    because the model + runtime are entirely
                    client-side (transformers.js + WebGPU). */}
                <option value="whisper-web">On-device (Whisper Turbo)</option>
                {/* Stale save from an iOS/Catalyst session: a
                    `client_only` provider is in the form. Render an
                    inert "— on-device, iOS only —" option so the
                    select has a value to display, and the user
                    sees why they can't actually use it on web. */}
                {(() => {
                  const current = platformForm.stt_provider ?? "openai";
                  const match = (schemas?.stt ?? []).find((p) => p.id === current);
                  if (match?.client_only && !WEB_CLIENT_STT.has(match.id)) {
                    return (
                      <option key={current} value={current} disabled>
                        {match.label} — iOS/Catalyst only
                      </option>
                    );
                  }
                  return null;
                })()}
              </select>
              {/* On-device Whisper never calls a server provider, so it
                  has no key to set. */}
              {platformForm.stt_provider === "deepgram-flux" && (
                <p className="text-xs text-gray-600">
                  Live mode streams what you say to Deepgram Flux from the
                  moment you start speaking. Flux decides when you've
                  finished from what you said, not just a pause. Uses the
                  Deepgram key from TTS.
                </p>
              )}
              {platformForm.stt_provider !== "whisper-web"
                && platformForm.stt_provider !== "deepgram-flux" && (
              <div>
                <label className="block text-xs text-gray-500 mb-1">API Key</label>
                <input
                  type="password"
                  value={platformForm.stt_api_key ?? ""}
                  onChange={(e) =>
                    setPlatformForm((f) => ({ ...f, stt_api_key: e.target.value }))
                  }
                  placeholder={
                    (platformForm.stt_provider ?? "openai") === "elevenlabs"
                      ? "xi-… (falls back to TTS ElevenLabs key, then env var)"
                      : "sk-… (falls back to env var)"
                  }
                  className="w-full bg-gray-800 rounded-lg px-3 py-2 text-sm outline-none"
                />
              </div>
              )}
            </fieldset>

            {/* Recognition Tuning — per-device, see
                LocalSttSettings. */}
            <fieldset className="space-y-4">
              <legend className="text-xs font-semibold text-gray-500 uppercase tracking-wider">
                Recognition Tuning
              </legend>
              <span
                className="inline-flex items-center gap-1.5 px-2 py-0.5 rounded-full
                           bg-blue-500/15 text-blue-300 text-[10px] font-mono tracking-wider
                           border border-blue-500/30"
              >
                <svg viewBox="0 0 16 16" width="10" height="10" fill="currentColor" aria-hidden>
                  <path d="M5 2a1 1 0 0 1 1-1h4a1 1 0 0 1 1 1v12a1 1 0 0 1-1 1H6a1 1 0 0 1-1-1V2zm1 1v10h4V3H6z"/>
                </svg>
                THIS DEVICE ONLY
              </span>
              <p className="text-xs text-gray-600">
                Mic characteristics differ per device — these are
                stored in this browser only. Adjust to reduce false
                transcriptions from ambient noise.
              </p>

              {/* Silence Threshold */}
              <div>
                <label className="flex justify-between text-xs text-gray-500 mb-1">
                  <span>Silence Threshold</span>
                  <span>{parseFloat(platformForm.stt_silence_threshold_db || "-35")} dB</span>
                </label>
                <input
                  type="range"
                  min={-50}
                  max={-10}
                  step={1}
                  value={parseFloat(platformForm.stt_silence_threshold_db || "-35")}
                  onChange={(e) =>
                    setPlatformForm((f) => ({ ...f, stt_silence_threshold_db: e.target.value }))
                  }
                  className="w-full accent-blue-500"
                />
                <p className="text-xs text-gray-600 mt-1">
                  Minimum dB level to detect speech. Higher = less sensitive to noise.
                </p>
              </div>

              {platformForm.stt_provider === "deepgram-flux" ? (
              <>
              {/* End-of-turn confidence (Flux) */}
              <div>
                <label className="flex justify-between text-xs text-gray-500 mb-1">
                  <span>End-of-Turn Confidence</span>
                  <span>{parseFloat(platformForm.stt_flux_eot_threshold || "0.7").toFixed(2)}</span>
                </label>
                <input
                  type="range"
                  min={0.5}
                  max={0.95}
                  step={0.05}
                  value={parseFloat(platformForm.stt_flux_eot_threshold || "0.7")}
                  onChange={(e) =>
                    setPlatformForm((f) => ({ ...f, stt_flux_eot_threshold: e.target.value }))
                  }
                  className="w-full accent-blue-500"
                />
                <p className="text-xs text-gray-600 mt-1">
                  How sure Flux must be that you've finished before the agent replies. Higher = fewer interruptions, slightly slower replies.
                </p>
              </div>

              {/* Max pause (Flux) */}
              <div>
                <label className="flex justify-between text-xs text-gray-500 mb-1">
                  <span>Max Pause</span>
                  <span>{platformForm.stt_flux_eot_timeout_ms || "3000"} ms</span>
                </label>
                <input
                  type="range"
                  min={1000}
                  max={6000}
                  step={250}
                  value={parseFloat(platformForm.stt_flux_eot_timeout_ms || "3000")}
                  onChange={(e) =>
                    setPlatformForm((f) => ({ ...f, stt_flux_eot_timeout_ms: e.target.value }))
                  }
                  className="w-full accent-blue-500"
                />
                <p className="text-xs text-gray-600 mt-1">
                  Silence after which your turn ends regardless.
                </p>
              </div>
              </>
              ) : (
              <>
              {/* Silence Timeout */}
              <div>
                <label className="flex justify-between text-xs text-gray-500 mb-1">
                  <span>Silence Timeout</span>
                  <span>{platformForm.stt_silence_timeout_ms || "500"} ms</span>
                </label>
                <input
                  type="range"
                  min={200}
                  max={2000}
                  step={50}
                  value={parseInt(platformForm.stt_silence_timeout_ms || "500")}
                  onChange={(e) =>
                    setPlatformForm((f) => ({ ...f, stt_silence_timeout_ms: e.target.value }))
                  }
                  className="w-full accent-blue-500"
                />
                <p className="text-xs text-gray-600 mt-1">
                  How long silence must last before ending a recording.
                </p>
              </div>

              {/* Min Duration */}
              <div>
                <label className="flex justify-between text-xs text-gray-500 mb-1">
                  <span>Min Duration</span>
                  <span>{platformForm.stt_min_duration_ms || "400"} ms</span>
                </label>
                <input
                  type="range"
                  min={200}
                  max={1000}
                  step={50}
                  value={parseInt(platformForm.stt_min_duration_ms || "400")}
                  onChange={(e) =>
                    setPlatformForm((f) => ({ ...f, stt_min_duration_ms: e.target.value }))
                  }
                  className="w-full accent-blue-500"
                />
                <p className="text-xs text-gray-600 mt-1">
                  Recordings shorter than this are discarded.
                </p>
              </div>

              </>
              )}

              {/* No-Speech Threshold (OpenAI / Whisper only) */}
              {(platformForm.stt_provider ?? "openai") === "openai" && (
              <div>
                <label className="flex justify-between text-xs text-gray-500 mb-1">
                  <span>No-Speech Filter</span>
                  <span>{parseFloat(platformForm.stt_no_speech_threshold || "0.5").toFixed(2)}</span>
                </label>
                <input
                  type="range"
                  min={0.1}
                  max={0.9}
                  step={0.05}
                  value={parseFloat(platformForm.stt_no_speech_threshold || "0.5")}
                  onChange={(e) =>
                    setPlatformForm((f) => ({ ...f, stt_no_speech_threshold: e.target.value }))
                  }
                  className="w-full accent-blue-500"
                />
                <p className="text-xs text-gray-600 mt-1">
                  Whisper segments with no-speech probability above this are filtered. Lower = stricter.
                </p>
              </div>
              )}
            </fieldset>
          </div>
          <div className="p-6 pt-2 border-t border-gray-800">
            <button
              onClick={handleSavePlatform}
              disabled={savingPlatform}
              className="bg-blue-600 hover:bg-blue-500 disabled:opacity-50 rounded-lg px-4 py-2
                         text-sm font-medium transition-colors"
              style={currentTheme !== "default" ? { backgroundColor: "var(--primary)", color: "var(--bg)" } : undefined}
            >
              {savingPlatform ? "Saving…" : "Save Settings"}
            </button>
          </div>
          </div>
        )}
        {/* ════════ Appearance Tab ════════ */}
        {tab === "appearance" && (
          <div className="flex-1 overflow-y-auto p-6 space-y-6">
            <div>
              <h3 className="text-sm font-semibold text-gray-400 uppercase tracking-wider mb-4">Theme</h3>
              <div className="flex gap-3">
                {(["default", "light", "tva", "tva_mono", "retro_green"] as ThemeName[]).map((name) => (
                  <button
                    key={name}
                    onClick={() => {
                      applyTheme(name);
                      setCurrentTheme(name);
                    }}
                    className={`px-6 py-3 rounded-lg text-sm font-medium transition-colors border ${
                      currentTheme === name
                        ? "bg-gray-700 text-white border-gray-500"
                        : "bg-gray-900 text-gray-400 border-gray-800 hover:bg-gray-800"
                    }`}
                  >
                    {{ default: "Default", light: "Light", tva: "TVA", tva_mono: "TVA Mono", retro_green: "Retro Green" }[name]}
                  </button>
                ))}
              </div>
              <p className="text-xs text-gray-600 mt-3">
                {currentTheme === "tva_mono"
                  ? "FOR ALL TIME. ALWAYS."
                  : currentTheme === "tva"
                  ? "FOR ALL TIME. ALWAYS."
                  : currentTheme === "light"
                  ? "Bright and clean."
                  : currentTheme === "retro_green"
                  ? "Phosphor on glass."
                  : "The standard Relay experience."}
              </p>
            </div>
          </div>
        )}
      </div>
    </div>
  );
}


// ── Per-agent field renderer with platform-default indicator ──────

interface AgentFieldProps {
  field: import("../providerSchemas").ProviderField;
  value: string;
  onChange: (v: string) => void;
}

function AgentField({ field, value, onChange }: AgentFieldProps) {
  const hasValue = !!value && !value.includes("•");
  const platformable = !!field.platform_key;
  const defaultSet = field.platform_default_set === true;
  let hint: { text: string; tone: "info" | "warn" } | null = null;
  if (platformable && !hasValue) {
    hint = defaultSet
      ? { text: "Platform default set — leave blank to use it", tone: "info" }
      : { text: "No platform default — set a value here", tone: "warn" };
  }
  return (
    <div>
      <label className="block text-xs text-gray-500 mb-1">{field.label}</label>
      <input
        type={field.type === "password" ? "password" : "text"}
        value={value}
        onChange={(e) => onChange(e.target.value)}
        placeholder={field.placeholder}
        className="w-full bg-gray-800 rounded-lg px-3 py-2 text-sm outline-none"
      />
      {hint && (
        <p className={`text-xs mt-1 ${hint.tone === "info" ? "text-gray-500" : "text-amber-500"}`}>
          {hint.text}
        </p>
      )}
    </div>
  );
}

// ── Provider Defaults tab ─────────────────────────────────────────

interface ProviderDefaultsTabProps {
  currentTheme: ThemeName;
}

function ProviderDefaultsTab({ currentTheme }: ProviderDefaultsTabProps) {
  const [groups, setGroups] = useState<ProviderDefaultsGroup[] | null>(null);
  const [edits, setEdits] = useState<Record<string, string>>({});
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const load = async () => {
    try {
      const res = await apiFetch("/v1/platform/provider-defaults");
      const data = await res.json();
      setGroups(data.groups ?? []);
      setEdits({});
    } catch (err) {
      console.error("Failed to load provider defaults", err);
      setError("Failed to load defaults.");
    }
  };

  useEffect(() => { load(); }, []);

  const handleSave = async () => {
    setSaving(true);
    setError(null);
    try {
      // Filter out unchanged + masked values so we don't accidentally clear keys.
      const payload: Record<string, string> = {};
      for (const [k, v] of Object.entries(edits)) {
        if (v.includes("•")) continue;
        payload[k] = v;
      }
      const res = await apiFetch("/v1/platform/provider-defaults", {
        method: "PUT",
        body: JSON.stringify({ values: payload }),
      });
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      const data = await res.json();
      setGroups(data.groups ?? []);
      setEdits({});
      invalidateProviderSchemas();
    } catch (err) {
      console.error("Save failed", err);
      setError("Save failed.");
    } finally {
      setSaving(false);
    }
  };

  if (groups === null) {
    return <div className="flex-1 p-6 text-gray-500 text-sm">Loading…</div>;
  }

  return (
    <div className="flex-1 flex flex-col min-h-0">
      <div className="flex-1 overflow-y-auto p-6 space-y-8 max-w-2xl">
        <p className="text-xs text-gray-500">
          These values are used as fallbacks when an agent doesn't specify its own.
          Leave any field blank to clear that default.
        </p>
        {groups.map((g) => (
          <section key={g.category} className="space-y-4">
            <h3 className="text-sm font-semibold text-gray-300 uppercase tracking-wider">
              {g.label}
            </h3>
            {g.providers.map((p) => (
              <fieldset key={p.id} className="space-y-2 border border-gray-800 rounded-lg p-4">
                <legend className="text-xs font-medium text-gray-400 px-1">{p.label}</legend>
                {p.fields.map((f) => {
                  const editing = f.platform_key in edits;
                  const value = editing ? edits[f.platform_key] : (f.value ?? "");
                  return (
                    <div key={f.platform_key}>
                      <label className="block text-xs text-gray-500 mb-1">{f.label}</label>
                      <input
                        type={f.type === "password" && !editing ? "password" : "text"}
                        value={value}
                        onChange={(e) => setEdits((m) => ({ ...m, [f.platform_key]: e.target.value }))}
                        placeholder={f.placeholder ?? ""}
                        className="w-full bg-gray-800 rounded-lg px-3 py-2 text-sm outline-none"
                      />
                    </div>
                  );
                })}
              </fieldset>
            ))}
          </section>
        ))}
      </div>
      <div className="p-6 pt-2 border-t border-gray-800 flex items-center gap-3">
        <button
          onClick={handleSave}
          disabled={saving || Object.keys(edits).length === 0}
          className="bg-blue-600 hover:bg-blue-500 disabled:opacity-50 rounded-lg px-4 py-2
                     text-sm font-medium transition-colors"
          style={currentTheme !== "default" ? { backgroundColor: "var(--primary)", color: "var(--bg)" } : undefined}
        >
          {saving ? "Saving…" : "Save Defaults"}
        </button>
        {error && <span className="text-xs text-red-400">{error}</span>}
      </div>
    </div>
  );
}
