import { useCallback, useEffect, useRef, useState } from "react";
import type { Agent, Message, Project, Session, UploadItem, WsEvent } from "../types";
import { randomUUID } from "../utils/uuid";
import { useAudioPlayer } from "./useAudioPlayer";
import { apiFetch, getWsUrl, listProjects } from "../api";
import { FluxSttSettings } from "../utils/localSttSettings";

/** A single file-change event observed on the WS, kept in a small ring
 * buffer so the workspace/project panel can render a "recent changes" feed
 * without re-fetching the directory listing. */
export interface FileChangeEvent {
  ts: number;
  kind: "project" | "workspace";
  scope: string; // project_id or agent_name
  path: string;
  change: "created" | "modified" | "deleted";
}

const FILE_CHANGE_BUFFER_SIZE = 200;
/** Sessions per page in the sidebar list (and per "Load more"). */
const SESSION_PAGE = 30;

/** Compaction-in-flight snapshot per session. Set on `compaction_started`,
 *  cleared on `_completed`/`_failed`/`_skipped`. Keyed by Relay
 *  session_id so a background compaction on a non-active session doesn't
 *  bleed into the current session's UI. */
export interface CompactingState {
  reason: string;
  inputTokens: number | null;
  contextWindow: number | null;
}

/** Ark's mid-turn activity: thinking traces, tool calls, tool results.
 *  Client accumulates these into a per-turn list for the "what is the
 *  agent doing right now" strip. Cleared on text_done / user send. */
export type AgentActivity =
  | { kind: "thinking"; text: string; ts: number }
  | { kind: "tool_call"; id: string; name: string; input: unknown; ts: number }
  | { kind: "tool_result"; id: string; output: unknown; error: boolean; ts: number };

/** Apply a change to one session in both the recent and starred lists. */
function patchSession(
  s: RelayState,
  sessionId: string,
  change: (sess: Session) => Session,
): Pick<RelayState, "sessions" | "starredSessions"> {
  const apply = (list: Session[]) =>
    list.map((x) => (x.session_id === sessionId ? change(x) : x));
  return { sessions: apply(s.sessions), starredSessions: apply(s.starredSessions) };
}

export interface RelayState {
  connected: boolean;
  activeSessionId: string | null;
  activeAgentName: string | null;
  activeSessionLabels: string[];
  activeSpeaker: string;
  status: string;
  lobbyMessages: Message[];
  sessionMessages: Message[];
  agents: Agent[];
  sessions: Session[];
  /** Every starred session, in the user's order. Loaded separately from
   * `sessions` (paged by recency) so old favorites still show up. */
  starredSessions: Session[];
  /** The last fetch filled its page, so there may be more to load. */
  sessionsHasMore: boolean;
  allLabels: string[];
  sttAvailable: boolean;
  projects: Project[];
  fileChanges: FileChangeEvent[];
  /** Map of Relay session_id → in-flight compaction snapshot. */
  compacting: Record<string, CompactingState>;
  /** Ark activity events for the currently-running agent turn. Cleared
   *  when the turn ends (text_done) or the user sends a new message. */
  activities: AgentActivity[];
  /** Distinct labels + project_ids in use across ALL of the user's
   *  sessions, not just the loaded 20-most-recent slice. Powers the
   *  sidebar filter dropdowns so values on older sessions remain
   *  filter-selectable. */
  sessionFacets: { labels: string[]; projectIds: string[] };
  /** In-flight and recently-completed uploads. Shared between the
   *  chat attach flow and the file-browser upload flow — each row is
   *  tagged with `origin` and (for browser) the target so the two
   *  surfaces can filter to just theirs. Completed rows self-remove
   *  after a short display hold; failures persist until dismissed. */
  uploads: UploadItem[];
}

/// IANA timezone of the browser at the moment of a send. Attached
/// to each user turn so ark's date-marker + env-stanza "today" line
/// are correct for the user's local frame of reference. Falls back
/// to `undefined` on environments without `Intl` support.
function _resolvedTimezone(): string | undefined {
  try {
    return Intl.DateTimeFormat().resolvedOptions().timeZone || undefined;
  } catch {
    return undefined;
  }
}

export function useRelay() {
  const ws = useRef<WebSocket | null>(null);
  const audioPlayer = useAudioPlayer();
  const audioPlayerRef = useRef(audioPlayer);
  audioPlayerRef.current = audioPlayer;

  const [state, setState] = useState<RelayState>({
    connected: false,
    activeSessionId: null,
    activeAgentName: null,
    activeSessionLabels: [],
    activeSpeaker: "operator",
    status: "idle",
    lobbyMessages: [],
    sessionMessages: [],
    agents: [],
    sessions: [],
    starredSessions: [],
    sessionsHasMore: false,
    allLabels: [],
    sttAvailable: false,
    projects: [],
    fileChanges: [],
    compacting: {},
    activities: [],
    sessionFacets: { labels: [], projectIds: [] },
    uploads: [],
  });

  // Live abort handles per upload id — kept outside setState so we
  // can call `.abort()` on Cancel without a stale-closure hazard.
  // Removed on completion / failure / cancel.
  const uploadAborters = useRef<Map<string, () => void>>(new Map());

  // Fetch agent list
  const refreshAgents = useCallback(async () => {
    try {
      const res = await apiFetch("/v1/agents?include_operator=true");
      const agents: Agent[] = await res.json();
      setState((s) => ({ ...s, agents }));
    } catch {
      // ignore
    }
  }, []);

  // Fetch ark projects (aggregated across every configured ark backend).
  // Quietly tolerates the no-ark-configured case — the response is just an
  // empty list, so the rest of the UI stays calm.
  const refreshProjects = useCallback(async () => {
    try {
      const projects = await listProjects();
      setState((s) => ({ ...s, projects }));
    } catch {
      // ignore — non-ark setups won't have projects
    }
  }, []);

  useEffect(() => {
    refreshAgents();
    refreshProjects();
  }, [refreshAgents, refreshProjects]);

  // Fetch all labels across the user's sessions (not just the 20 most-recent).
  const fetchLabels = useCallback(async () => {
    try {
      const res = await apiFetch("/v1/labels");
      const labels: { label_id: string; name: string }[] = await res.json();
      setState((s) => ({ ...s, allLabels: labels.map((l) => l.name).sort() }));
    } catch {
      // ignore
    }
  }, []);

  // Fetch the sessions list for the current query (search / label /
  // project), remembered here so background refreshes — session entered,
  // left, created — reload what the user is looking at instead of
  // resetting to the newest page. Passing `opts` sets a new query and
  // starts back at one page; `loadMoreSessions` grows it. With `search`
  // the server ranks by relevance across message text and attaches a
  // snippet (`match`) to each result.
  const sessionQuery = useRef<{ search?: string; label?: string; project?: string; limit: number }>({
    limit: SESSION_PAGE,
  });
  const sessionFetchSeq = useRef(0);
  const fetchSessions = useCallback(async (opts?: { search?: string; label?: string; project?: string }) => {
    if (opts) sessionQuery.current = { ...opts, limit: SESSION_PAGE };
    const q = sessionQuery.current;
    const seq = ++sessionFetchSeq.current;
    try {
      const params = new URLSearchParams();
      if (q.search?.trim()) params.set("search", q.search.trim());
      if (q.label) params.set("label", q.label);
      if (q.project) params.set("project", q.project);
      params.set("limit", String(q.limit));
      const res = await apiFetch(`/v1/sessions?${params.toString()}`);
      const sessions: Session[] = await res.json();
      // Typing fires overlapping requests; only the latest may land.
      if (seq !== sessionFetchSeq.current) return;
      setState((s) => ({ ...s, sessions, sessionsHasMore: sessions.length >= q.limit }));
    } catch {
      // ignore
    }
  }, []);

  const loadMoreSessions = useCallback(() => {
    sessionQuery.current = {
      ...sessionQuery.current,
      limit: sessionQuery.current.limit + SESSION_PAGE,
    };
    return fetchSessions();
  }, [fetchSessions]);

  // ── Starred sessions ──────────────────────────────────────────────
  const starredFetchSeq = useRef(0);
  const fetchStarredSessions = useCallback(async () => {
    const seq = ++starredFetchSeq.current;
    try {
      const res = await apiFetch("/v1/sessions?starred=true");
      const starredSessions: Session[] = await res.json();
      if (seq !== starredFetchSeq.current) return;
      setState((s) => ({ ...s, starredSessions }));
    } catch {
      // ignore
    }
  }, []);

  // Bring local state in line with the server's starred order: reorder
  // in place when every session is already loaded, otherwise refetch.
  const applyStarredOrder = useCallback((ids: string[]) => {
    const idSet = new Set(ids);
    setState((s) => {
      const byId = new Map(s.starredSessions.map((x) => [x.session_id, x]));
      const reordered = ids.map((id) => byId.get(id)).filter((x): x is Session => !!x);
      const missing = reordered.length !== ids.length;
      // A session we don't have yet (starred on another device): fetch
      // the full list. Deferred out of the updater; duplicate calls are
      // harmless since only the latest fetch lands.
      if (missing) queueMicrotask(() => { fetchStarredSessions(); });
      return {
        ...s,
        sessions: s.sessions.map((x) => ({ ...x, starred: idSet.has(x.session_id) })),
        starredSessions: missing ? s.starredSessions : reordered,
      };
    });
  }, [fetchStarredSessions]);

  // Star (added at the end) or unstar. Local state changes right away;
  // the server's answer settles the order.
  const setStarred = useCallback(async (sessionId: string, starred: boolean) => {
    setState((s) => {
      const next = patchSession(s, sessionId, (x) => ({ ...x, starred }));
      if (starred) {
        const sess = s.sessions.find((x) => x.session_id === sessionId);
        if (sess && !next.starredSessions.some((x) => x.session_id === sessionId)) {
          next.starredSessions = [...next.starredSessions, { ...sess, starred: true, match: null }];
        }
      } else {
        next.starredSessions = next.starredSessions.filter((x) => x.session_id !== sessionId);
      }
      return { ...s, ...next };
    });
    try {
      const res = await apiFetch(`/v1/sessions/${sessionId}/star`, {
        method: "PUT",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ starred }),
      });
      const { session_ids } = await res.json();
      applyStarredOrder(session_ids);
    } catch {
      fetchStarredSessions();
    }
  }, [applyStarredOrder, fetchStarredSessions]);

  // Reorder the starred list to `ids` (drag and drop).
  const reorderStarred = useCallback(async (ids: string[]) => {
    setState((s) => {
      const byId = new Map(s.starredSessions.map((x) => [x.session_id, x]));
      const reordered = ids.map((id) => byId.get(id)).filter((x): x is Session => !!x);
      return reordered.length === s.starredSessions.length
        ? { ...s, starredSessions: reordered }
        : s;
    });
    try {
      const res = await apiFetch("/v1/sessions/starred", {
        method: "PUT",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ session_ids: ids }),
      });
      const { session_ids } = await res.json();
      applyStarredOrder(session_ids);
    } catch {
      fetchStarredSessions();
    }
  }, [applyStarredOrder, fetchStarredSessions]);

  // Fetch distinct labels + project_ids across the user's full session
  // history — powers the sidebar filter dropdowns so values on older
  // sessions (past the 20-most-recent cap) are still selectable.
  const fetchSessionFacets = useCallback(async () => {
    try {
      const res = await apiFetch("/v1/sessions/facets");
      const facets: { labels: string[]; project_ids: string[] } = await res.json();
      setState((s) => ({
        ...s,
        sessionFacets: { labels: facets.labels, projectIds: facets.project_ids },
      }));
    } catch {
      // ignore
    }
  }, []);

  // Reconnection state
  const intentionalDisconnect = useRef(false);
  const reconnectTimer = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  const reconnectDelay = useRef(1000);
  // Tracks current activeSessionId so reconnect callbacks can re-resume.
  const activeSessionIdRef = useRef<string | null>(null);
  activeSessionIdRef.current = state.activeSessionId;
  // Suppress the operator greeting + its TTS audio after a reconnect — the
  // greeting is sent unconditionally on every new WS connection and would
  // otherwise pollute the active session's conversation log.
  const suppressNextGreeting = useRef(false);
  const suppressNextAudio = useRef(false);
  // Streaming STT (Deepgram Flux mode): whoever owns the mic hears
  // when the server ends a turn, or when the socket drops one.
  const sttStreamEndListener = useRef<((streamId: number | null, reason: string) => void) | null>(null);
  // Per-turn latency breadcrumbs, logged as `[voice-timing]` at the
  // first reply audio. Measured from when the turn was judged over:
  // Flux's end of turn, or the local silence timeout (cloud upload).
  const voiceTiming = useRef<{
    mode: string; endedAt: number; server?: Record<string, number | null>;
    transcriptMs?: number; firstTextMs?: number;
  } | null>(null);

  // Connect to lobby
  const connect = useCallback(() => {
    // Clean up any pending reconnect
    if (reconnectTimer.current) clearTimeout(reconnectTimer.current);
    // Close existing socket if any
    if (ws.current && ws.current.readyState <= WebSocket.OPEN) {
      ws.current.close();
    }

    // Capture the in-session state BEFORE opening the new socket so the
    // onopen callback can decide whether this is a reconnect-mid-session.
    const resumingSessionId = activeSessionIdRef.current;
    if (resumingSessionId) {
      suppressNextGreeting.current = true;
      suppressNextAudio.current = true;
    }

    const socket = new WebSocket(getWsUrl("/v1/lobby"));

    socket.onopen = () => {
      reconnectDelay.current = 1000; // Reset backoff on success
      setState((s) => ({ ...s, connected: true }));
      fetchSessions();
      fetchStarredSessions();
      fetchLabels();
      fetchSessionFacets();
      refreshAgents();
      refreshProjects();
      apiFetch("/v1/agents/stt/status")
        .then((r) => r.json())
        .then((data: { available: boolean }) =>
          setState((s) => ({ ...s, sttAvailable: data.available }))
        )
        .catch(() => {});
      // Re-establish the previously-active session on the server side so
      // subsequent messages aren't routed to the lobby.
      if (resumingSessionId) {
        socket.send(JSON.stringify({
          type: "resume_session",
          payload: { session_id: resumingSessionId },
        }));
      }
    };

    socket.onclose = () => {
      setState((s) => ({ ...s, connected: false, status: "disconnected" }));
      // Any streaming-STT turn died with the socket.
      sttStreamEndListener.current?.(null, "disconnected");
      // Auto-reconnect unless intentionally disconnected
      if (!intentionalDisconnect.current) {
        const delay = reconnectDelay.current;
        reconnectDelay.current = Math.min(delay * 2, 30000); // Exponential backoff, max 30s
        reconnectTimer.current = setTimeout(() => {
          console.log(`[WS] Reconnecting in ${delay}ms...`);
          connect();
        }, delay);
      }
    };

    socket.onmessage = (ev) => {
      const event: WsEvent = JSON.parse(ev.data);

      switch (event.type) {
        case "state_update":
          setState((s) => {
            const next: typeof s = {
              ...s,
              activeSpeaker: event.payload.active_speaker,
              status: event.payload.status,
            };
            // If we were streaming and the turn ended without text_done, mark interrupted
            if (event.payload.status !== "processing") {
              const msgs = [...s.sessionMessages];
              const last = msgs[msgs.length - 1];
              if (last?.streaming) {
                msgs[msgs.length - 1] = { ...last, streaming: false, interrupted: true };
                next.sessionMessages = msgs;
              }
            }
            return next;
          });
          break;

        case "text":
          if (voiceTiming.current && voiceTiming.current.firstTextMs === undefined
              && event.payload.speaker === "operator") {
            voiceTiming.current.firstTextMs = Math.round(performance.now() - voiceTiming.current.endedAt);
          }
          if (suppressNextGreeting.current && event.payload.speaker === "operator") {
            suppressNextGreeting.current = false;
            break;
          }
          setState((s) => {
            // If the event is targeted at a specific session and that
            // session isn't the one we're currently in, ignore the live
            // broadcast — the message has already been persisted on the
            // server, the unread badge will signal the user, and
            // history-on-resume will replay it when they navigate over.
            if (
              event.payload.session_id &&
              event.payload.session_id !== s.activeSessionId
            ) {
              return s;
            }
            if (s.activeSessionId) {
              const isAgent = event.payload.speaker !== "operator";
              // Only cross-session injected `text` events carry a
              // `session_id` in payload — that's what distinguishes
              // them from the session's own greetings/responses.
              // We tag the message with the source speaker only in
              // that case, so the header appears exclusively for
              // different-agent injections and not for ordinary
              // agent turns.
              const isInjected = !!event.payload.session_id;
              return {
                ...s,
                sessionMessages: [
                  ...s.sessionMessages,
                  {
                    role: isAgent ? "agent" : "operator",
                    text_content: event.payload.text,
                    ...(isAgent && isInjected && event.payload.speaker
                      ? { metadata: { speaker: event.payload.speaker } }
                      : {}),
                  },
                ],
              };
            }
            return {
              ...s,
              lobbyMessages: [
                ...s.lobbyMessages,
                { role: "operator", text_content: event.payload.text },
              ],
            };
          });
          break;

        case "handoff":
          break;

        case "session_entered":
          setState((s) => ({
            ...s,
            activeSessionId: event.payload.session_id,
            activeAgentName: event.payload.agent_name,
            activeSessionLabels: event.payload.labels || [],
            sessionMessages: [],
            activities: [],
          }));
          fetchSessions();
          // A freshly-created session can introduce a new project_id
          // the facets endpoint didn't know about.
          fetchSessionFacets();
          break;

        case "session_left":
          audioPlayerRef.current.stop();
          setState((s) => ({
            ...s,
            activeSessionId: null,
            activeAgentName: null,
            activeSessionLabels: [],
            sessionMessages: [],
            activities: [],
          }));
          fetchSessions();
          break;

        case "session_history":
          setState((s) => ({
            ...s,
            sessionMessages: event.payload.messages,
          }));
          break;

        case "text_start":
          setState((s) => {
            if (s.activeSessionId) {
              // Defensive: any prior bubble still marked streaming was
              // orphaned (a cancelled turn that never emitted its
              // text_done, or a race between state_update and text_start).
              // Close them so their thinking dots go away instead of
              // lingering behind the new turn's bubble.
              const swept = s.sessionMessages.map((m) =>
                m.streaming ? { ...m, streaming: false, interrupted: true } : m
              );
              return {
                ...s,
                sessionMessages: [
                  ...swept,
                  {
                    role: "agent",
                    text_content: "",
                    streaming: true,
                    created_at: new Date().toISOString(),
                  },
                ],
              };
            }
            return s;
          });
          break;

        case "text_delta":
          if (voiceTiming.current && voiceTiming.current.firstTextMs === undefined) {
            voiceTiming.current.firstTextMs = Math.round(performance.now() - voiceTiming.current.endedAt);
          }
          setState((s) => {
            if (!s.activeSessionId) return s;
            const msgs = [...s.sessionMessages];
            const last = msgs[msgs.length - 1];
            if (last && last.streaming) {
              msgs[msgs.length - 1] = {
                ...last,
                text_content: last.text_content + event.payload.delta,
              };
            }
            // Once visible text starts flowing, hide the activity strip
            // — the bubble itself is now the progress indicator. Any
            // mid-response tool call re-populates it. Preserve
            // reference-identity when already empty so we don't churn
            // a re-render on every delta.
            const activities = s.activities.length === 0 ? s.activities : [];
            return { ...s, sessionMessages: msgs, activities };
          });
          break;

        case "text_done":
          setState((s) => {
            if (!s.activeSessionId) return s;
            const msgs = [...s.sessionMessages];
            const last = msgs[msgs.length - 1];
            if (last && last.streaming) {
              msgs[msgs.length - 1] = {
                ...last,
                text_content: event.payload.text,
                streaming: false,
                // Set when the server-side stopped this turn (client
                // pressed Stop → ark fired `done {stopped: true}`).
                // MessageBubble already renders the interrupted state.
                ...(event.payload.interrupted ? { interrupted: true } : {}),
                // Attach the diagnostics metadata (token usage etc.) the
                // server reports at end of turn so the Diagnostics view can
                // render it on this bubble.
                ...(event.payload.metadata ? { metadata: event.payload.metadata } : {}),
                created_at: last.created_at ?? new Date().toISOString(),
              };
            }
            // Turn's over — clear the "current activity" strip. The
            // activities were only relevant while the agent was still
            // working; the bubble now shows the response itself.
            return { ...s, sessionMessages: msgs, activities: [] };
          });
          break;

        case "session_named":
          setState((s) => ({
            ...s,
            ...patchSession(s, event.payload.session_id, (sess) => ({ ...sess, name: event.payload.name })),
          }));
          break;

        case "session_renamed":
          setState((s) => ({
            ...s,
            ...patchSession(s, event.payload.session_id, (sess) => ({ ...sess, name: event.payload.name })),
          }));
          break;

        case "session_labels_updated":
          setState((s) => ({
            ...s,
            ...patchSession(s, event.payload.session_id, (sess) => ({ ...sess, labels: event.payload.labels })),
            activeSessionLabels:
              s.activeSessionId === event.payload.session_id
                ? event.payload.labels
                : s.activeSessionLabels,
          }));
          fetchLabels();
          fetchSessionFacets();
          break;

        case "session_status":
          setState((s) => ({
            ...s,
            ...patchSession(s, event.payload.session_id, (sess) => ({ ...sess, status: event.payload.status })),
          }));
          break;

        case "starred_sessions":
          applyStarredOrder(event.payload.session_ids);
          break;

        case "session_unread":
          setState((s) => ({
            ...s,
            ...patchSession(s, event.payload.session_id, (sess) => ({ ...sess, has_unread: event.payload.has_unread })),
          }));
          break;

        case "session_deleted":
          audioPlayerRef.current.stop();
          setState((s) => ({
            ...s,
            sessions: s.sessions.filter(
              (sess) => sess.session_id !== event.payload.session_id
            ),
            starredSessions: s.starredSessions.filter(
              (sess) => sess.session_id !== event.payload.session_id
            ),
            activeSessionId:
              s.activeSessionId === event.payload.session_id
                ? null
                : s.activeSessionId,
            activeAgentName:
              s.activeSessionId === event.payload.session_id
                ? null
                : s.activeAgentName,
            activeSessionLabels:
              s.activeSessionId === event.payload.session_id
                ? []
                : s.activeSessionLabels,
            sessionMessages:
              s.activeSessionId === event.payload.session_id
                ? []
                : s.sessionMessages,
          }));
          // Delete may have removed the last session with a given
          // label or project — refresh so those drop out of the filter
          // dropdowns.
          fetchSessionFacets();
          break;

        case "agent_file": {
          // Same attachment shape the backend sends in session history.
          const { attachment } = event.payload;
          setState((s) => {
            if (s.activeSessionId !== event.payload.session_id) return s;
            return {
              ...s,
              sessionMessages: [
                ...s.sessionMessages,
                {
                  role: "agent",
                  text_content: event.payload.description || "",
                  attachments: [attachment],
                },
              ],
            };
          });
          break;
        }

        case "audio_start":
          if (suppressNextAudio.current) break;
          audioPlayerRef.current.start();
          break;

        case "audio_chunk":
          if (voiceTiming.current) {
            const t = voiceTiming.current;
            voiceTiming.current = null;
            console.log("[voice-timing]", {
              mode: t.mode,
              transcript_ms: t.transcriptMs,
              first_text_ms: t.firstTextMs,
              first_audio_ms: Math.round(performance.now() - t.endedAt),
              ...(t.server ? { server: t.server } : {}),
            });
          }
          if (suppressNextAudio.current) break;
          audioPlayerRef.current.enqueue(
            event.payload.data, event.payload.sequence,
            event.payload.format, event.payload.sample_rate,
          );
          break;

        case "audio_done":
          if (suppressNextAudio.current) {
            suppressNextAudio.current = false;
            break;
          }
          audioPlayerRef.current.done();
          break;

        case "stt_stream_end": {
          const { stream_id, reason, timings } = event.payload;
          console.log(`[STT][stream] server ended stream ${stream_id ?? "-"} (${reason})`, timings ?? "");
          sttStreamEndListener.current?.(stream_id, reason);
          if (["model", "timeout", "manual", "max_duration", "closed"].includes(reason)) {
            voiceTiming.current = { mode: "flux", endedAt: performance.now(), server: timings };
          }
          break;
        }

        case "transcription":
          console.log(`[STT] transcription received: "${event.payload.text}"`);
          if (voiceTiming.current && voiceTiming.current.transcriptMs === undefined) {
            voiceTiming.current.transcriptMs = Math.round(performance.now() - voiceTiming.current.endedAt);
          }
          setState((s) => {
            if (s.activeSessionId) {
              return {
                ...s,
                sessionMessages: [
                  ...s.sessionMessages,
                  { role: "user", text_content: event.payload.text },
                ],
              };
            }
            return {
              ...s,
              lobbyMessages: [
                ...s.lobbyMessages,
                { role: "user", text_content: event.payload.text },
              ],
            };
          });
          break;

        case "project_file_changed": {
          // Backend forwards the raw ark event verbatim under `payload`. ark
          // emits flat events, so it may also nest as `payload.payload` —
          // tolerate both for safety.
          const p = (event.payload as { payload?: typeof event.payload }).payload ?? event.payload;
          setState((s) => ({
            ...s,
            fileChanges: [
              ...s.fileChanges.slice(-(FILE_CHANGE_BUFFER_SIZE - 1)),
              {
                ts: Date.now(),
                kind: "project",
                scope: p.project_id,
                path: p.path,
                change: p.change,
              },
            ],
          }));
          break;
        }

        case "workspace_file_changed": {
          const p = (event.payload as { payload?: typeof event.payload }).payload ?? event.payload;
          setState((s) => ({
            ...s,
            fileChanges: [
              ...s.fileChanges.slice(-(FILE_CHANGE_BUFFER_SIZE - 1)),
              {
                ts: Date.now(),
                kind: "workspace",
                scope: p.agent_name,
                path: p.path,
                change: p.change,
              },
            ],
          }));
          break;
        }

        case "agent_activity":
          setState((s) => {
            // Ignore activity for a non-active session — the strip
            // only reflects what the currently-viewed session is doing.
            if (event.payload.session_id !== s.activeSessionId) return s;
            const detail = event.payload.detail as Record<string, unknown>;
            const now = Date.now();
            if (event.payload.kind === "thinking") {
              const delta = String(detail.delta ?? "");
              // Accumulate consecutive thinking deltas into a single
              // activity entry — otherwise we'd get a new row per token.
              const last = s.activities[s.activities.length - 1];
              if (last && last.kind === "thinking") {
                const updated: AgentActivity = { ...last, text: last.text + delta, ts: now };
                return { ...s, activities: [...s.activities.slice(0, -1), updated] };
              }
              return { ...s, activities: [...s.activities, { kind: "thinking", text: delta, ts: now }] };
            }
            if (event.payload.kind === "tool_call") {
              return {
                ...s,
                activities: [...s.activities, {
                  kind: "tool_call",
                  id: String(detail.id ?? ""),
                  name: String(detail.name ?? "tool"),
                  input: detail.input,
                  ts: now,
                }],
              };
            }
            if (event.payload.kind === "tool_result") {
              return {
                ...s,
                activities: [...s.activities, {
                  kind: "tool_result",
                  id: String(detail.id ?? ""),
                  output: detail.output,
                  error: Boolean(detail.error),
                  ts: now,
                }],
              };
            }
            return s;
          });
          break;

        case "compaction_started":
          setState((s) => ({
            ...s,
            compacting: {
              ...s.compacting,
              [event.payload.session_id]: {
                reason: event.payload.reason,
                inputTokens: event.payload.input_tokens,
                contextWindow: event.payload.context_window,
              },
            },
          }));
          break;

        case "compaction_completed":
          setState((s) => {
            const nextCompacting = { ...s.compacting };
            delete nextCompacting[event.payload.session_id];
            // Append the summary marker to sessionMessages only if this
            // event is for the currently-active session; other sessions'
            // markers will be picked up next time they're resumed
            // (session_history includes persisted `compaction`-role rows).
            const isActive = s.activeSessionId === event.payload.session_id;
            const nextMessages = isActive
              ? [...s.sessionMessages, {
                  role: "compaction",
                  text_content: event.payload.summary,
                  created_at: new Date().toISOString(),
                  metadata: { reason: event.payload.reason },
                }]
              : s.sessionMessages;
            return {
              ...s,
              compacting: nextCompacting,
              sessionMessages: nextMessages,
            };
          });
          break;

        case "compaction_failed":
        case "compaction_skipped":
          setState((s) => {
            const nextCompacting = { ...s.compacting };
            delete nextCompacting[event.payload.session_id];
            return { ...s, compacting: nextCompacting };
          });
          if (event.type === "compaction_failed") {
            console.error(
              "[compaction] failed:", event.payload.code, event.payload.message,
            );
          }
          break;

        case "date_marker":
          // Ark fires this when the current user turn's local date
          // differs from the previous turn's — append a subtle
          // divider so the user sees the gap. Only inlined for the
          // active session; v1 doesn't persist markers in Relay
          // history, so inactive sessions wouldn't pick it up anyway.
          setState((s) => {
            if (s.activeSessionId !== event.payload.session_id) return s;
            return {
              ...s,
              sessionMessages: [
                ...s.sessionMessages,
                {
                  role: "date_marker",
                  text_content: "",
                  created_at: new Date().toISOString(),
                  metadata: {
                    to_date: event.payload.to_date,
                    elapsed_days: event.payload.elapsed_days,
                    timezone: event.payload.timezone,
                  },
                },
              ],
            };
          });
          break;

        case "session_error":
          setState((s) => {
            // Only surface inline if it concerns the currently-open
            // session; other sessions pick the marker up next resume
            // via session_history. Sweep any streaming bubble first —
            // an in-flight turn that died deserves an interrupted
            // marker so the thinking dots don't linger, then drop the
            // error divider immediately below.
            const isActive = s.activeSessionId === event.payload.session_id;
            if (!isActive) return s;
            const swept = s.sessionMessages.map((m) =>
              m.streaming ? { ...m, streaming: false, interrupted: true } : m
            );
            return {
              ...s,
              sessionMessages: [
                ...swept,
                {
                  role: "error",
                  text_content: event.payload.marker_text,
                  created_at: new Date().toISOString(),
                  metadata: {
                    code: event.payload.code,
                    message: event.payload.message,
                  },
                },
              ],
              activities: [],
            };
          });
          break;

        case "session_project_changed":
          setState((s) => {
            // Mirror the new binding into the session list so the chip
            // and filter dropdowns update without a refetch. Only
            // append the divider message to the active session — other
            // sessions will pick it up on their next resume via
            // session_history.
            const next = patchSession(s, event.payload.session_id, (sess) => ({
              ...sess, project_id: event.payload.to_project_id,
            }));
            const isActive = s.activeSessionId === event.payload.session_id;
            const nextMessages = isActive
              ? [...s.sessionMessages, {
                  role: "project_change",
                  text_content: event.payload.marker_text,
                  created_at: new Date().toISOString(),
                  metadata: {
                    from_project_id: event.payload.from_project_id,
                    to_project_id: event.payload.to_project_id,
                    from_project_name: event.payload.from_project_name,
                    to_project_name: event.payload.to_project_name,
                  },
                }]
              : s.sessionMessages;
            return { ...s, ...next, sessionMessages: nextMessages };
          });
          fetchSessionFacets();
          break;

        case "error":
          console.error("Relay error:", event.payload.message);
          break;
      }
    };

    ws.current = socket;
  }, [fetchSessions, fetchStarredSessions, applyStarredOrder]);

  // Auto-connect on mount, reconnect on visibility change, cleanup on unmount
  useEffect(() => {
    connect();

    // Reconnect immediately when tab becomes visible (e.g., laptop wake)
    const handleVisibility = () => {
      if (document.visibilityState === "visible" && (!ws.current || ws.current.readyState !== WebSocket.OPEN)) {
        reconnectDelay.current = 1000;
        connect();
      }
    };
    document.addEventListener("visibilitychange", handleVisibility);

    return () => {
      document.removeEventListener("visibilitychange", handleVisibility);
      intentionalDisconnect.current = true;
      if (reconnectTimer.current) clearTimeout(reconnectTimer.current);
      audioPlayerRef.current.stop();
      ws.current?.close();
      ws.current = null;
    };
  }, [connect]);

  // Disconnect from lobby
  const disconnect = useCallback(() => {
    intentionalDisconnect.current = true;
    if (reconnectTimer.current) clearTimeout(reconnectTimer.current);
    audioPlayerRef.current.stop();
    ws.current?.close();
    ws.current = null;
    setState((s) => ({
      ...s,
      connected: false,
      activeSessionId: null,
      activeAgentName: null,
      activeSessionLabels: [],
      lobbyMessages: [],
      sessionMessages: [],
      sessions: [],
      status: "idle",
      activeSpeaker: "operator",
    }));
  }, []);

  // Send text message (routes to lobby or session based on server state)
  const sendMessage = useCallback((text: string) => {
    if (!ws.current || ws.current.readyState !== WebSocket.OPEN) return;

    // Add user message to the appropriate list
    const now = new Date().toISOString();
    setState((s) => {
      if (s.activeSessionId) {
        // Sending a follow-up implicitly interrupts any in-flight agent
        // turn. Close its streaming bubble locally right now so the
        // "thinking" dots go away immediately — the backend will cancel
        // the old task, but that takes a round-trip; meanwhile the
        // client should reflect the interrupt visually.
        const swept = s.sessionMessages.map((m) =>
          m.streaming ? { ...m, streaming: false, interrupted: true } : m
        );
        return {
          ...s,
          sessionMessages: [...swept, { role: "user", text_content: text, created_at: now }],
          // Wipe any leftover activity from the interrupted turn so the
          // strip doesn't stale-render into the new turn.
          activities: [],
        };
      }
      return {
        ...s,
        lobbyMessages: [...s.lobbyMessages, { role: "user", text_content: text, created_at: now }],
      };
    });

    const tz = _resolvedTimezone();
    ws.current.send(JSON.stringify({
      type: "text_input",
      payload: tz ? { text, timezone: tz } : { text },
    }));
  }, []);

  // Append a user attachment to the conversation log. The file is already
  // uploaded server-side (and proxied to ark if applicable); this just makes
  // it visible. Returns no events to the server — ark already knows about
  // the upload via the REST POST path.
  const appendUserAttachment = useCallback((attachment: import("../types").FileAttachment) => {
    setState((s) => {
      const msg: Message = { role: "user", text_content: "", attachments: [attachment] };
      if (s.activeSessionId) {
        return { ...s, sessionMessages: [...s.sessionMessages, msg] };
      }
      return { ...s, lobbyMessages: [...s.lobbyMessages, msg] };
    });
  }, []);

  /// Ask the backend to stop the currently-running turn on this ark
  /// session. Ark's mid-turn cancel unwinds the turn and emits a
  /// terminal `done {stopped: true}` which lands back here as a
  /// `text_done` with `interrupted: true` — so the streaming bubble
  /// gets its interrupted affordance via the existing text_done
  /// path. Silent no-op for non-ark sessions or when nothing's in
  /// flight (backend enforces both).
  const stopSession = useCallback((sessionId: string) => {
    if (!ws.current || ws.current.readyState !== WebSocket.OPEN) return;
    ws.current.send(
      JSON.stringify({ type: "stop_session", payload: { session_id: sessionId } })
    );
  }, []);

  // Send audio for STT transcription
  const sendAudio = useCallback((audioBase64: string, format: string) => {
    if (!ws.current || ws.current.readyState !== WebSocket.OPEN) {
      console.warn("[STT] WebSocket not open, cannot send audio");
      return;
    }
    console.log(`[STT] sending audio_input: ${audioBase64.length} base64 chars, format=${format}`);
    voiceTiming.current = { mode: "server", endedAt: performance.now() };
    const tz = _resolvedTimezone();
    ws.current.send(
      JSON.stringify({
        type: "audio_input",
        payload: tz
          ? { data: audioBase64, format, timezone: tz }
          : { data: audioBase64, format },
      })
    );
  }, []);

  // ── Streaming STT (Deepgram Flux mode) ──────────────────────────
  // The mic opens a turn at speech onset, streams raw 16-bit PCM as
  // binary frames, and the server answers `stt_stream_end` when Flux
  // decides the turn is over. Order matters (start, then audio), and a
  // single WebSocket preserves it.
  const sendSttStreamStart = useCallback((streamId: number, sampleRate: number) => {
    if (!ws.current || ws.current.readyState !== WebSocket.OPEN) return;
    const tz = _resolvedTimezone();
    ws.current.send(JSON.stringify({
      type: "stt_stream_start",
      payload: {
        stream_id: streamId,
        sample_rate: sampleRate,
        eot_threshold: FluxSttSettings.getEotThreshold(),
        eot_timeout_ms: FluxSttSettings.getEotTimeoutMs(),
        ...(tz ? { timezone: tz } : {}),
      },
    }));
  }, []);

  const sendSttStreamAudio = useCallback((pcm: ArrayBuffer) => {
    if (!ws.current || ws.current.readyState !== WebSocket.OPEN) return;
    ws.current.send(pcm);
  }, []);

  const sendSttStreamStop = useCallback((streamId: number) => {
    if (!ws.current || ws.current.readyState !== WebSocket.OPEN) return;
    ws.current.send(JSON.stringify({ type: "stt_stream_stop", payload: { stream_id: streamId } }));
  }, []);

  /** Register the (single) handler for server-ended streams. Returns
   *  an unsubscribe. */
  const onSttStreamEnd = useCallback(
    (fn: (streamId: number | null, reason: string) => void) => {
      sttStreamEndListener.current = fn;
      return () => {
        if (sttStreamEndListener.current === fn) sttStreamEndListener.current = null;
      };
    },
    [],
  );

  // Leave current agent session, return to lobby
  const leaveSession = useCallback(() => {
    if (!ws.current || ws.current.readyState !== WebSocket.OPEN) return;
    ws.current.send(JSON.stringify({ type: "leave_session" }));
  }, []);

  // Resume a specific session by ID
  const resumeSession = useCallback((sessionId: string) => {
    if (!ws.current || ws.current.readyState !== WebSocket.OPEN) return;
    ws.current.send(
      JSON.stringify({ type: "resume_session", payload: { session_id: sessionId } })
    );
  }, []);

  // Delete a session by ID
  const deleteSession = useCallback(async (sessionId: string) => {
    await apiFetch(`/v1/sessions/${sessionId}`, { method: "DELETE" });
    setState((s) => {
      const next = {
        ...s,
        sessions: s.sessions.filter((sess) => sess.session_id !== sessionId),
        starredSessions: s.starredSessions.filter((sess) => sess.session_id !== sessionId),
      };
      if (s.activeSessionId === sessionId) {
        next.activeSessionId = null;
        next.activeAgentName = null;
        next.activeSessionLabels = [];
        next.sessionMessages = [];
        next.activeSpeaker = "operator";
        next.status = "ready";
      }
      return next;
    });
  }, []);

  // Rename a session
  const renameSession = useCallback((sessionId: string, name: string) => {
    if (!ws.current || ws.current.readyState !== WebSocket.OPEN) return;
    ws.current.send(
      JSON.stringify({ type: "rename_session", payload: { session_id: sessionId, name } })
    );
  }, []);

  // Update session labels
  const updateSessionLabels = useCallback((sessionId: string, labels: string[]) => {
    if (!ws.current || ws.current.readyState !== WebSocket.OPEN) return;
    ws.current.send(
      JSON.stringify({ type: "update_session_labels", payload: { session_id: sessionId, labels } })
    );
  }, []);

  // Update agent config
  const updateAgentConfig = useCallback(
    async (agentId: string, config: { voice_settings?: Record<string, number>; voice_id?: string; tts_provider?: string; persona_prompt?: string }) => {
      const res = await apiFetch(`/v1/agents/${agentId}/config`, {
        method: "PATCH",
        body: JSON.stringify(config),
      });
      const updated: Agent = await res.json();
      setState((s) => ({
        ...s,
        agents: s.agents.map((a) => (a.agent_id === agentId ? updated : a)),
      }));
    },
    []
  );

  const stopAudio = useCallback(() => {
    audioPlayerRef.current.stop();
  }, []);

  /// Trigger ark session compaction. The visible UI update (chip on,
  /// divider added after) arrives via the WS event stream, not this
  /// call's return.
  const compactSession = useCallback(async (sessionId: string) => {
    const { compactSession: doCompact } = await import("../api");
    return doCompact(sessionId);
  }, []);

  /// Reassign / detach a session's ark project binding. Ark echoes the
  /// change over the WS (`session_project_changed`), which drives the
  /// session-list chip refresh + transcript divider. We return the
  /// updated session so the caller can await + close its dialog once
  /// the write is durable.
  const setSessionProject = useCallback(async (
    sessionId: string, projectId: string | null,
  ) => {
    const { setSessionProject: doSet } = await import("../api");
    const updated = await doSet(sessionId, projectId);
    // Update the row immediately so callers don't have to wait for the
    // WS event to reflect the change in the sidebar.
    setState((s) => ({
      ...s,
      ...patchSession(s, sessionId, (sess) => ({
        ...sess,
        project_id: updated.project_id ?? null,
        project_server_id: updated.project_server_id ?? null,
      })),
    }));
    // The project the session used to be bound to may have just lost
    // its last session; the new one may just have gained its first.
    // Refresh so filter dropdowns don't lag behind.
    fetchSessionFacets();
    return updated;
  }, [fetchSessionFacets]);

  const toggleMute = useCallback(() => {
    audioPlayerRef.current.setMuted(!audioPlayerRef.current.muted);
  }, []);

  // ── Live mode (web push-to-talk) ────────────────────────────────
  //
  // Flips two things on in lockstep: the AudioPlayer (so TTS chunks
  // actually play) and the backend's per-connection `is_live_mode`
  // flag (so the agent is routed through voice-mode instructions
  // and TTS fires). Exiting flips both back off. Mic capture itself
  // lives in a separate hook (`useLiveMic`) that `LiveModeControls`
  // owns; this view-model slice just coordinates the player + WS.
  const [isLiveMode, setIsLiveMode] = useState(false);

  const enterLiveMode = useCallback(() => {
    audioPlayerRef.current.setMuted(false);
    if (ws.current && ws.current.readyState === WebSocket.OPEN) {
      ws.current.send(
        // `pcm_stream`: our player handles raw PCM chunks, so the server
        // may speak replies over a streaming TTS connection.
        JSON.stringify({ type: "set_live_mode", payload: { enabled: true, pcm_stream: true } }),
      );
    }
    setIsLiveMode(true);
  }, []);

  const exitLiveMode = useCallback(() => {
    audioPlayerRef.current.setMuted(true);
    audioPlayerRef.current.stop();
    if (ws.current && ws.current.readyState === WebSocket.OPEN) {
      ws.current.send(
        JSON.stringify({ type: "set_live_mode", payload: { enabled: false } }),
      );
    }
    setIsLiveMode(false);
  }, []);

  /// Barge-in: the user started speaking while the agent was still
  /// talking. Tell the backend to cancel the active agent turn,
  /// and stop any in-flight TTS playback locally so the user
  /// doesn't hear the agent's trailing words. Mirrors what iOS
  /// does when VAD trips mid-playback.
  const sendInterrupt = useCallback(() => {
    audioPlayerRef.current.stop();
    if (!ws.current || ws.current.readyState !== WebSocket.OPEN) return;
    ws.current.send(JSON.stringify({ type: "interrupt" }));
  }, []);

  // ── Upload registry helpers ─────────────────────────────────────
  //
  // Small state-mutation primitives used by both origins (chat and
  // browser). Each origin composes them into its own upload flow via
  // the shared `uploadWithProgress` primitive in api.ts. The row's
  // lifecycle is:
  //
  //   startUpload → many updateUploadProgress → completeUpload
  //                                           → failUpload
  //                                           → cancelUpload
  //
  // Successful and cancelled rows self-remove after a short hold so
  // users see the "done" state briefly before it fades. Failed rows
  // persist until the user dismisses them, so they don't miss the
  // error.

  const startUpload = useCallback((row: UploadItem, aborter: () => void) => {
    uploadAborters.current.set(row.id, aborter);
    setState((s) => ({ ...s, uploads: [...s.uploads, row] }));
  }, []);

  const updateUploadProgress = useCallback(
    (id: string, uploadedBytes: number) => {
      setState((s) => ({
        ...s,
        uploads: s.uploads.map((u) =>
          u.id === id ? { ...u, uploadedBytes } : u,
        ),
      }));
    }, [],
  );

  const _removeUploadAfterHold = useCallback((id: string, ms: number) => {
    setTimeout(() => {
      setState((s) => ({ ...s, uploads: s.uploads.filter((u) => u.id !== id) }));
    }, ms);
  }, []);

  const completeUpload = useCallback((id: string) => {
    uploadAborters.current.delete(id);
    setState((s) => ({
      ...s,
      uploads: s.uploads.map((u) =>
        u.id === id
          ? { ...u, status: "done" as const, uploadedBytes: u.sizeBytes }
          : u,
      ),
    }));
    _removeUploadAfterHold(id, 900);
  }, [_removeUploadAfterHold]);

  const failUpload = useCallback((id: string, error: string) => {
    uploadAborters.current.delete(id);
    setState((s) => ({
      ...s,
      uploads: s.uploads.map((u) =>
        u.id === id ? { ...u, status: "failed" as const, error } : u,
      ),
    }));
    // Errors stick around until the user dismisses them explicitly.
  }, []);

  const cancelUpload = useCallback((id: string) => {
    const abort = uploadAborters.current.get(id);
    if (abort) abort();
    uploadAborters.current.delete(id);
    setState((s) => ({
      ...s,
      uploads: s.uploads.map((u) =>
        u.id === id ? { ...u, status: "cancelled" as const } : u,
      ),
    }));
    _removeUploadAfterHold(id, 600);
  }, [_removeUploadAfterHold]);

  const dismissUpload = useCallback((id: string) => {
    uploadAborters.current.delete(id);
    setState((s) => ({ ...s, uploads: s.uploads.filter((u) => u.id !== id) }));
  }, []);

  /// Attach files to a chat session. Each file becomes a row in the
  /// upload registry (rendered by the strip above InputBar), streams
  /// bytes with real progress via the shared uploader, and on success
  /// pipes the resulting FileAttachment into the conversation. Runs
  /// with a concurrency cap of 3 so a batch pick doesn't saturate.
  const uploadChatFiles = useCallback(async (
    files: FileList | File[],
    sessionId: string | null,
  ) => {
    const { uploadWithProgress } = await import("../api");
    const list = Array.from(files);
    const CONCURRENCY = 3;
    let cursor = 0;

    const runOne = async (file: File) => {
      const id = randomUUID();
      const qs = sessionId ? `?session_id=${encodeURIComponent(sessionId)}` : "";
      const form = new FormData();
      form.append("file", file);
      const handle = uploadWithProgress("POST", `/v1/files${qs}`, form, {
        onProgress: (loaded) => updateUploadProgress(id, loaded),
      });
      startUpload({
        id, origin: "chat",
        filename: file.name, sizeBytes: file.size,
        uploadedBytes: 0, status: "uploading",
        sessionId: sessionId ?? undefined,
        startedAt: Date.now(),
      }, handle.abort);
      try {
        const res = await handle.promise;
        const att = res.json() as import("../types").FileAttachment;
        // Append the attachment first, so the pill shows in the
        // conversation before the row fades out.
        appendUserAttachment(att);
        completeUpload(id);
      } catch (e) {
        const name = (e as { name?: string })?.name;
        if (name === "AbortError") return;  // cancelUpload already handled it
        failUpload(id, String(e instanceof Error ? e.message : e));
      }
    };

    const workers: Promise<void>[] = [];
    for (let i = 0; i < Math.min(CONCURRENCY, list.length); i++) {
      workers.push((async function pump() {
        while (cursor < list.length) {
          const idx = cursor++;
          await runOne(list[idx]);
        }
      })());
    }
    await Promise.all(workers);
  }, [startUpload, updateUploadProgress, completeUpload, failUpload, appendUserAttachment]);

  /// Upload files into a project or workspace directory via the file
  /// browser. Each file goes through the shared uploader + registry
  /// so the browser can render its own progress strip filtered to
  /// browser-origin rows.
  const uploadBrowserFiles = useCallback(async (
    kind: "project" | "workspace",
    targetId: string,
    targetDir: string,
    files: FileList | File[],
    server?: string,
  ) => {
    const { uploadWithProgress, fsTarget } = await import("../api");
    const list = Array.from(files);
    const CONCURRENCY = 3;
    let cursor = 0;

    const runOne = async (file: File) => {
      const id = randomUUID();
      const t = fsTarget(kind, targetId, server);
      const path = targetDir ? `${targetDir}/${file.name}` : file.name;
      const url = `${t.base}/${path.replace(/^\/+/, "")}${t.q}`;
      const handle = uploadWithProgress("PUT", url, file, {
        contentType: file.type || "application/octet-stream",
        onProgress: (loaded) => updateUploadProgress(id, loaded),
      });
      startUpload({
        id, origin: "browser",
        filename: file.name, sizeBytes: file.size,
        uploadedBytes: 0, status: "uploading",
        target: { kind, id: targetId, path, server },
        startedAt: Date.now(),
      }, handle.abort);
      try {
        await handle.promise;
        completeUpload(id);
      } catch (e) {
        const name = (e as { name?: string })?.name;
        if (name === "AbortError") return;
        failUpload(id, String(e instanceof Error ? e.message : e));
      }
    };

    const workers: Promise<void>[] = [];
    for (let i = 0; i < Math.min(CONCURRENCY, list.length); i++) {
      workers.push((async function pump() {
        while (cursor < list.length) {
          const idx = cursor++;
          await runOne(list[idx]);
        }
      })());
    }
    await Promise.all(workers);
  }, [startUpload, updateUploadProgress, completeUpload, failUpload]);

  return {
    ...state,
    connect,
    disconnect,
    sendMessage,
    sendAudio,
    sendSttStreamStart,
    sendSttStreamAudio,
    sendSttStreamStop,
    onSttStreamEnd,
    leaveSession,
    resumeSession,
    deleteSession,
    renameSession,
    updateSessionLabels,
    updateAgentConfig,
    refreshAgents,
    refreshProjects,
    fetchSessions,
    loadMoreSessions,
    setStarred,
    reorderStarred,
    fetchLabels,
    appendUserAttachment,
    stopAudio,
    muted: audioPlayer.muted,
    toggleMute,
    isLiveMode,
    enterLiveMode,
    exitLiveMode,
    sendInterrupt,
    compactSession,
    setSessionProject,
    stopSession,
    startUpload,
    updateUploadProgress,
    completeUpload,
    failUpload,
    cancelUpload,
    dismissUpload,
    uploadChatFiles,
    uploadBrowserFiles,
  };
}

