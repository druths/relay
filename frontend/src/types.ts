export type RoutingKind = "text" | "voice";

export interface Agent {
  agent_id: string;
  name: string;
  persona_prompt: string;
  tts_provider: string;
  voice_id: string;
  voice_settings: Record<string, number>;
  llm_provider: string;
  llm_model: string;
  llm_base_url: string | null;
  llm_api_key: string | null;
  tts_api_key: string | null;
  /** OpenRouter request options per kind of turn, e.g. {voice: {provider: {sort: "latency"}}}. */
  llm_routing: Partial<Record<RoutingKind, Record<string, unknown>>>;
  is_operator: boolean;
  sort_order: number;
  status: "healthy" | "error" | "unknown";
  status_message: string;
}

export interface PlatformSettings {
  stt_provider: string;
  stt_api_key: string | null;
  // VAD params. Returned by the server for one-time per-device
  // migration seeding, but the authoritative store is now the
  // client's `localStorage` (see `utils/localSttSettings.ts`).
  // Mark optional because the server will stop sending these
  // eventually.
  stt_silence_threshold_db?: number;
  stt_silence_timeout_ms?: number;
  stt_min_duration_ms?: number;
  stt_attack_debounce_ms?: number;
  stt_no_speech_threshold: number;
}

export interface Session {
  session_id: string;
  agent_id: string;
  agent_name: string;
  status: string;
  created_at: string;
  last_active: string;
  name: string | null;
  summary: string | null;
  labels: string[];
  has_unread: boolean;
  starred?: boolean;
  /** External-system session ids, keyed by provider. e.g. `ark` → the ark
   * server-side session id used by `post_to_session` and cron entries. */
  provider_state?: Record<string, string>;
  /** Optional ark project binding. `project_server_id` disambiguates the
   * project_id across multiple ark backends. */
  project_id?: string | null;
  project_server_id?: string | null;
  /** Search results only: the best-matching message, as plain and
   * highlighted runs. Null when only the title/summary matched. */
  match?: SessionSearchMatch | null;
}

export interface SessionSearchMatch {
  message_id: string;
  role: string;
  created_at: string;
  segments: { text: string; hit: boolean }[];
}

/** ark project — fetched via the Relay passthrough `GET /v1/projects`. */
export interface Project {
  id: string;
  name: string;
  description?: string | null;
  project_context?: string | null;
  root?: string;
  created_at?: string;
  deleted_at?: string | null;
  /** Set by Relay's aggregator so subsequent ops can be routed to the right
   * ark backend. */
  server_id: string;
}

/** One entry in a directory listing returned by `GET /projects/{id}/files/...`
 * or `GET /agents/{id}/workspace/files/...`. */
export interface DirEntry {
  name: string;
  is_dir: boolean;
  size: number;
  mtime: number;
}

export interface DirListing {
  path: string;
  entries: DirEntry[];
}

/** A single upload's live progress state. Shared by both surfaces
 *  that trigger uploads — the chat attach button and the file
 *  browser — so the same visual strip can render either. Each row
 *  tags itself with `origin` so a surface can filter to just its own
 *  uploads. */
export interface UploadItem {
  /** Unique id (uuid-ish), stable across the upload's lifetime. */
  id: string;
  origin: "chat" | "browser";
  filename: string;
  sizeBytes: number;
  uploadedBytes: number;
  status: "uploading" | "done" | "failed" | "cancelled";
  /** Populated when `status === "failed"`. */
  error?: string;
  /** Chat-origin uploads: which Relay session they attach into. */
  sessionId?: string;
  /** Browser-origin uploads: which filesystem target they land in.
   *  `scope` is the ark server_id (base_url) — used to match against
   *  file-tree views open in a specific project on a specific ark. */
  target?: {
    kind: "project" | "workspace";
    id: string;
    path: string;
    server?: string;
  };
  /** Wall-clock start; used for the auto-dismiss timer on completion. */
  startedAt: number;
}

export interface FileAttachment {
  file_id: string;
  filename: string;
  mime_type: string;
  size_bytes: number;
  url: string;
  /** Optional workspace/project reference. When present, the pill
   *  becomes tap-to-open-in-editor for openable file types and falls
   *  back to download-on-tap only for binaries. Absent on legacy or
   *  user-upload attachments — those stay download-only. */
  kind?: "workspace" | "project";
  /** For `kind: "workspace"`, the ark agent name owning the workspace.
   *  For `kind: "project"`, the ark project id. */
  scope?: string;
  /** Path relative to the workspace or project root. */
  path?: string;
  /** ark server_id hosting the file; required to open project files
   *  when more than one ark is configured. */
  server?: string | null;
}

export interface MessageMetadata {
  usage?: {
    input_tokens?: number;
    output_tokens?: number;
    context_window?: number;
    model?: string;
    /** Time to first token of the turn's first model call. */
    ttft_ms?: number;
    /** Summed wall-clock of the turn's model calls. */
    duration_ms?: number;
    /** Model calls in the turn; present only when more than one. */
    llm_calls?: number;
    /** Speed hint the turn was sent with (e.g. "fast"). */
    speed?: string;
  };
  /** Set on `role: "compaction"` marker rows. Reason strings match
   * ark's: `auto:proactive`, `auto:reactive`, `client-invoked`,
   * `client-supplied`, or a `disabled:*` variant. */
  reason?: string;
  /** Set on `role: "project_change"` marker rows. Both endpoints may
   *  be null (detach / first-time-assign). Names are the human labels
   *  ark resolved at change-time so they stay correct across renames. */
  from_project_id?: string | null;
  to_project_id?: string | null;
  from_project_name?: string | null;
  to_project_name?: string | null;
  /** Set on `role: "error"` marker rows. `code` is ark's classified
   *  RunError kind (`context_too_long` / `rate_limit` / `auth` /
   *  `token_budget_exceeded` / `other`); `message` is the raw provider
   *  text — the divider renders both so users can copy details into
   *  bug reports without leaving the app. */
  code?: string;
  message?: string;
  /** Source agent name on cross-session-injected agent messages. Only
   *  set when the message was posted from a *different* agent's
   *  session via `post_to_session`. Normal turns from the session's
   *  own agent leave this unset so the client renders them as ordinary
   *  flow (no header). Compared between consecutive messages to
   *  decide whether to draw a boundary. */
  speaker?: string;
  /** Date-marker fields: set on `role: "date_marker"` rows (ark day
   *  boundary). `to_date` is the ISO date of the new user turn,
   *  `elapsed_days` the whole-day gap, `timezone` the IANA zone the
   *  comparison was computed in. */
  to_date?: string;
  elapsed_days?: number;
  timezone?: string | null;
}

export interface Message {
  message_id?: string;
  role: string;
  text_content: string;
  created_at?: string;
  streaming?: boolean;
  interrupted?: boolean;
  attachments?: FileAttachment[];
  /** Per-message diagnostics (e.g. ark token usage). Empty/absent on
   * messages that pre-date the diagnostics work or come from providers
   * that don't report usage. */
  metadata?: MessageMetadata;
}

// WebSocket event types

export interface WsStateUpdate {
  type: "state_update";
  payload: {
    active_speaker: string;
    status: string;
    session_id: string | null;
  };
}

export interface WsTextEvent {
  type: "text";
  payload: {
    speaker: string;
    text: string;
    /** Set when the event targets a specific session (e.g. ark
     * injected_message). If absent, the event applies to the user's current
     * conversation context. */
    session_id?: string;
  };
}

export interface WsHandoffEvent {
  type: "handoff";
  payload: {
    from: string;
    to: string;
    play_earcon: boolean;
  };
}

export interface WsSessionEntered {
  type: "session_entered";
  payload: {
    session_id: string;
    agent_name: string;
    labels: string[];
  };
}

export interface WsSessionLeft {
  type: "session_left";
  payload: {
    session_id: string | null;
  };
}

export interface WsSessionHistory {
  type: "session_history";
  payload: {
    messages: Message[];
  };
}

export interface WsSessionNamed {
  type: "session_named";
  payload: {
    session_id: string;
    name: string;
  };
}

export interface WsTextStart {
  type: "text_start";
  payload: {
    speaker: string;
  };
}

export interface WsTextDelta {
  type: "text_delta";
  payload: {
    speaker: string;
    delta: string;
  };
}

export interface WsTextDone {
  type: "text_done";
  payload: {
    speaker: string;
    text: string;
    metadata?: MessageMetadata;
    /** Set when the turn ended via the client's Stop button (ark
     *  cancelled mid-turn). Clients render the bubble with the
     *  interrupted affordance. Omitted on natural completions. */
    interrupted?: boolean;
    /** Ark's stop_reason (e.g. `"stopped"`); present alongside
     *  `interrupted`. Not surfaced in the UI today but kept for
     *  future diagnostics. */
    stop_reason?: string;
  };
}

export interface WsAudioStart {
  type: "audio_start";
  payload: {
    speaker: string;
  };
}

export interface WsAudioChunk {
  type: "audio_chunk";
  payload: {
    speaker: string;
    data: string;
    /** "mp3" (one decodable file per chunk) or "pcm16" (raw 16-bit
     *  mono little-endian samples at `sample_rate`, from streaming TTS). */
    format: string;
    sequence: number;
    sample_rate?: number;
  };
}

export interface WsAudioDone {
  type: "audio_done";
  payload: {
    speaker: string;
  };
}

export interface WsTranscription {
  type: "transcription";
  payload: {
    text: string;
  };
}

/** The server ended a streaming-STT turn (Deepgram Flux mode): stop
 *  sending its audio. `reason` is Flux's trigger (`model`, `timeout`,
 *  `manual`) or `cancelled` / `error` / `no_stream`. */
export interface WsSttStreamEnd {
  type: "stt_stream_end";
  payload: {
    stream_id: number | null;
    reason: string;
    timings?: Record<string, number | null>;
  };
}

export interface WsSessionRenamed {
  type: "session_renamed";
  payload: {
    session_id: string;
    name: string;
  };
}

export interface WsSessionLabelsUpdated {
  type: "session_labels_updated";
  payload: {
    session_id: string;
    labels: string[];
  };
}

export interface WsSessionDeleted {
  type: "session_deleted";
  payload: {
    session_id: string;
  };
}

export interface WsSessionStatus {
  type: "session_status";
  payload: {
    session_id: string;
    status: string;
  };
}

/** The user's starred session IDs, in their order. */
export interface WsStarredSessions {
  type: "starred_sessions";
  payload: {
    session_ids: string[];
  };
}

export interface WsSessionUnread {
  type: "session_unread";
  payload: {
    session_id: string;
    has_unread: boolean;
  };
}

export interface WsError {
  type: "error";
  payload: {
    message: string;
  };
}

export interface WsAgentFile {
  type: "agent_file";
  payload: {
    session_id: string;
    description?: string | null;
    attachment: FileAttachment;
  };
}

/** Live event from ark when a project's filesystem changes. Forwarded
 * verbatim by the Relay backend; clients filter by `project_id`. */
export interface WsProjectFileChanged {
  type: "project_file_changed";
  payload: {
    type?: "project_file_changed";
    project_id: string;
    path: string;
    change: "created" | "modified" | "deleted";
  };
}

/** Live event from ark when an agent workspace's filesystem changes. */
export interface WsWorkspaceFileChanged {
  type: "workspace_file_changed";
  payload: {
    type?: "workspace_file_changed";
    agent_name: string;
    path: string;
    change: "created" | "modified" | "deleted";
  };
}

// ── Session compaction ─────────────────────────────────────────────
// Relay forwards ark's four compaction events verbatim (plus session_id
// and agent_name for routing). Clients render a "compacting…" chip
// between `_started` and `_completed`/`_failed`/`_skipped`, and a
// divider in the transcript when a `compaction`-role marker arrives.

export interface WsCompactionStarted {
  type: "compaction_started";
  payload: {
    session_id: string;
    agent_name: string;
    reason: string;
    input_tokens: number | null;
    context_window: number | null;
    model: string | null;
  };
}

export interface WsCompactionCompleted {
  type: "compaction_completed";
  payload: {
    session_id: string;
    agent_name: string;
    reason: string;
    summary: string;
  };
}

export interface WsCompactionFailed {
  type: "compaction_failed";
  payload: {
    session_id: string;
    agent_name: string;
    reason: string;
    code: string;
    message: string;
  };
}

export interface WsCompactionSkipped {
  type: "compaction_skipped";
  payload: {
    session_id: string;
    agent_name: string;
    reason: string;
    input_tokens: number | null;
    context_window: number | null;
  };
}

// ── Agent activity ────────────────────────────────────────────────
// Streamed mid-turn from ark: "thinking" (streaming deltas of the
// model's internal reasoning), "tool_call" (structured invocation),
// and "tool_result" (the invocation's output). Each event carries
// the raw ark payload verbatim so clients can render as much detail
// as they want. Clients accumulate into a per-turn activity list
// that clears on text_done / new user send.

/** Fires when a session's turn terminates with a `RunError`. Clients
 *  should sweep any in-flight streaming bubble to interrupted and drop
 *  a divider into the transcript with the error code + message. Codes
 *  match ark's RunError set — `context_too_long`, `rate_limit`, `auth`,
 *  `token_budget_exceeded`, `other`. */
export interface WsSessionError {
  type: "session_error";
  payload: {
    session_id: string;
    agent_name: string;
    code: string;
    message: string;
    /** Server-composed "code: message" label so all clients render the
     *  same divider text. */
    marker_text: string;
  };
}

/** Fires when a session's ark project binding is (re)assigned or
 *  detached. Only real changes emit — no-op PATCHes are silent. Clients
 *  should update the session's `project_id` in place and drop a
 *  divider into the transcript at the marker's arrival point. */
export interface WsSessionProjectChanged {
  type: "session_project_changed";
  payload: {
    session_id: string;
    agent_name: string;
    from_project_id: string | null;
    from_project_name: string | null;
    to_project_id: string | null;
    to_project_name: string | null;
    /** Server-pre-composed label so all clients render the same text
     *  ("Project changed: A → B", "Project set: X", "Project cleared…"). */
    marker_text: string;
    changed_at: number | null;
  };
}

/** Ark day-boundary marker: fires when the current user turn's local
 *  calendar date differs from the previous user turn's. Rendered as
 *  an inline divider so the user sees the gap. Not persisted on
 *  Relay's side in v1 — live only. */
export interface WsDateMarker {
  type: "date_marker";
  payload: {
    session_id: string;
    /** ISO-8601 (YYYY-MM-DD) date of the previous user turn. */
    from_date: string;
    /** ISO-8601 date of the current user turn. */
    to_date: string;
    /** Whole-day gap between `from_date` and `to_date`. */
    elapsed_days: number;
    /** IANA zone name the date comparison was computed in. */
    timezone: string | null;
    /** Ark-side `messages.id` for durable cursor dedupe. */
    event_id: number | null;
  };
}

export type AgentActivityKind = "thinking" | "tool_call" | "tool_result";

export interface WsAgentActivity {
  type: "agent_activity";
  payload: {
    session_id: string;
    speaker: string;
    kind: AgentActivityKind;
    /** Raw ark event body. Shapes:
     *  - thinking: `{ type: "thinking", delta: string }`
     *  - tool_call: `{ type: "tool_call", id, name, input }`
     *  - tool_result: `{ type: "tool_result", id, output, error }`
     */
    detail: Record<string, unknown>;
  };
}

export type WsEvent =
  | WsStateUpdate
  | WsTextEvent
  | WsHandoffEvent
  | WsSessionEntered
  | WsSessionLeft
  | WsSessionHistory
  | WsSessionNamed
  | WsTextStart
  | WsTextDelta
  | WsTextDone
  | WsAudioStart
  | WsAudioChunk
  | WsAudioDone
  | WsTranscription
  | WsSttStreamEnd
  | WsSessionRenamed
  | WsSessionLabelsUpdated
  | WsSessionDeleted
  | WsSessionStatus
  | WsSessionUnread
  | WsStarredSessions
  | WsAgentFile
  | WsProjectFileChanged
  | WsWorkspaceFileChanged
  | WsCompactionStarted
  | WsCompactionCompleted
  | WsCompactionFailed
  | WsCompactionSkipped
  | WsAgentActivity
  | WsSessionProjectChanged
  | WsSessionError
  | WsDateMarker
  | WsError;
