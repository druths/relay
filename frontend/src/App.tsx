import { useCallback, useEffect, useRef, useState, type DragEvent } from "react";
import { isAuthenticated, clearToken } from "./hooks/useAuth";
import { LoginPage } from "./components/LoginPage";
import { useRelay } from "./hooks/useRelay";
import { StatusOrb } from "./components/StatusOrb";
import { ConversationLog } from "./components/ConversationLog";
import { TextInput } from "./components/TextInput";
import { AgentActivityStrip } from "./components/AgentActivityStrip";
import { FilterMenu } from "./components/FilterMenu";
import { AgentSelector } from "./components/AgentSelector";
import { AgentManagement } from "./components/AgentManagement";
import { ProjectManager } from "./components/ProjectManager";
import { FileBrowserPanel } from "./components/FileBrowserPanel";
import { CreateChatDialog } from "./components/CreateChatDialog";
import { EndpointCheckDialog } from "./components/EndpointCheckDialog";
import { SetProjectDialog } from "./components/SetProjectDialog";
import { copyToClipboard } from "./utils/clipboard";
import type { Agent, Session } from "./types";
import { FileEditorTab } from "./components/FileEditorTab";
import { UploadProgressStrip } from "./components/UploadProgressStrip";
import { LiveModeControls } from "./components/LiveModeControls";

function App() {
  const [authed, setAuthed] = useState(isAuthenticated());

  if (!authed) {
    return <LoginPage onLogin={() => setAuthed(true)} />;
  }

  return <RelayApp onLogout={() => { clearToken(); setAuthed(false); }} />;
}

function RelayApp({ onLogout }: { onLogout: () => void }) {
  const relay = useRelay();
  const [showSettings, setShowSettings] = useState(false);
  const [showProjects, setShowProjects] = useState(false);
  const [showFileBrowser, setShowFileBrowser] = useState(false);
  /** When set, the `CreateChatDialog` is presented for this agent. Cleared
   * on close or after the dialog finishes creating a session. */
  const [createChatAgent, setCreateChatAgent] = useState<Agent | null>(null);
  /** When set, the `EndpointCheckDialog` is presented for this agent. */
  const [endpointCheckAgent, setEndpointCheckAgent] = useState<Agent | null>(null);
  const [menuOpenId, setMenuOpenId] = useState<string | null>(null);
  const [renamingId, setRenamingId] = useState<string | null>(null);
  const [renameValue, setRenameValue] = useState("");
  const [confirmingDeleteId, setConfirmingDeleteId] = useState<string | null>(null);
  // Session ID awaiting a compaction confirm. Null when no modal open.
  const [confirmingCompactId, setConfirmingCompactId] = useState<string | null>(null);
  const [compactError, setCompactError] = useState<string | null>(null);
  const [settingProjectSessionId, setSettingProjectSessionId] = useState<string | null>(null);
  // Session whose "Copy Session ID" row just flashed. Cleared on a
  // timer so the row's label reverts from "Copied" back to normal.
  const [copiedSessionId, setCopiedSessionId] = useState<string | null>(null);
  const [starredCollapsed, setStarredCollapsed] = useState(
    () => localStorage.getItem("relay_sidebar_starred_collapsed") === "1",
  );
  const toggleStarredCollapsed = () => {
    setStarredCollapsed((c) => {
      localStorage.setItem("relay_sidebar_starred_collapsed", c ? "0" : "1");
      return !c;
    });
  };
  const [labelFilter, setLabelFilter] = useState<string | null>(null);
  const [projectFilter, setProjectFilter] = useState<string | null>(null);
  const [sessionSearch, setSessionSearch] = useState("");
  const searchRef = useRef<HTMLInputElement>(null);

  // In-session state
  const [showSessionMenu, setShowSessionMenu] = useState(false);
  const [renamingSession, setRenamingSession] = useState(false);
  const [sessionRenameValue, setSessionRenameValue] = useState("");
  const [editingLabels, setEditingLabels] = useState(false);
  const [labelInputValue, setLabelInputValue] = useState("");

  // Per-session file tabs. The conversation is always the leading tab (id
  // `"conversation"`) and can't be closed. Files open into additional tabs
  // here when the user clicks them in the FileBrowserPanel. Ephemeral —
  // cleared when the session changes.
  interface FileTabState {
    tabId: string;        // `${kind}:${targetId}:${path}` — stable per file
    kind: "project" | "workspace";
    targetId: string;     // project_id or agent_id
    path: string;
    server?: string;
    /** ark `agent_name` (workspace) or `project_id` (project) — what
     * `FileEditorTab` uses to match `fileChanges` events. */
    scope: string;
    dirty: boolean;
  }
  const [openTabs, setOpenTabs] = useState<FileTabState[]>([]);
  /** Which file tab is currently shown in the top split pane. null when
   * no files are open (conversation takes the full pane) — `"conversation"`
   * is no longer a value because conversation lives below the splitter
   * permanently now. */
  const [activeTabId, setActiveTabId] = useState<string | null>(null);

  // Keep a stable ref to `openTabs` so the session-change effect can
  // inspect current dirty state without re-firing every time tabs
  // change (which would trigger the confirm on every edit).
  const openTabsRef = useRef(openTabs);
  useEffect(() => { openTabsRef.current = openTabs; }, [openTabs]);

  // Reset tabs whenever the session changes — leaving a session ditches
  // any open editors. Warn before dropping unsaved edits so the user
  // doesn't lose work. Clean tabs close silently.
  useEffect(() => {
    const dirty = openTabsRef.current.filter((t) => t.dirty);
    if (dirty.length > 0) {
      const names = dirty.map((t) => t.path).join("\n  • ");
      if (!window.confirm(
        `You have unsaved edits in:\n  • ${names}\n\nLeave the session and discard them?`,
      )) {
        // Snap `activeSessionId` back to the previous value so the
        // dirty tabs stay with their session.
        // (`relay.resumeSession` is the gentle "re-enter" primitive.)
        // We leak the previous id via a ref since relay owns it.
        return;
      }
    }
    setOpenTabs([]);
    setActiveTabId(null);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [relay.activeSessionId]);

  // Browser-level unload guard: if the user tries to close the tab,
  // refresh, or navigate away while any editor tab is dirty, warn.
  // The browser requires `returnValue` to be set on the event; the
  // exact string is ignored by modern browsers (they show their own
  // generic prompt) but needs to be truthy.
  useEffect(() => {
    const anyDirty = openTabs.some((t) => t.dirty);
    if (!anyDirty) return;
    const handler = (e: BeforeUnloadEvent) => {
      e.preventDefault();
      e.returnValue = "";
    };
    window.addEventListener("beforeunload", handler);
    return () => window.removeEventListener("beforeunload", handler);
  }, [openTabs]);

  const openFileTab = useCallback((
    kind: "project" | "workspace", targetId: string, path: string,
    server: string | undefined, scope: string,
  ) => {
    const tabId = `${kind}:${targetId}:${path}`;
    setOpenTabs((tabs) =>
      tabs.find((t) => t.tabId === tabId)
        ? tabs
        : [...tabs, { tabId, kind, targetId, path, server, scope, dirty: false }],
    );
    setActiveTabId(tabId);
  }, []);

  const closeFileTab = useCallback((tabId: string) => {
    setOpenTabs((tabs) => {
      const tab = tabs.find((t) => t.tabId === tabId);
      if (tab?.dirty && !window.confirm("Discard unsaved changes?")) return tabs;
      const next = tabs.filter((t) => t.tabId !== tabId);
      setActiveTabId((curr) => {
        if (curr !== tabId) return curr;
        // Closing the active tab → fall back to the last remaining one,
        // or null if we just closed the only open file.
        return next.length > 0 ? next[next.length - 1].tabId : null;
      });
      return next;
    });
  }, []);

  // Splitter between the file pane (top) and the conversation (bottom).
  // Defaults to 360px, clamped on drag, persisted across reloads.
  const [filePaneHeight, setFilePaneHeight] = useState<number>(() => {
    const stored = Number(localStorage.getItem("relay_file_pane_height"));
    return Number.isFinite(stored) && stored >= 100 ? stored : 360;
  });
  const splitterDrag = useRef<{ y: number; h: number } | null>(null);

  const onSplitterDown = (e: React.PointerEvent<HTMLDivElement>) => {
    splitterDrag.current = { y: e.clientY, h: filePaneHeight };
    (e.target as HTMLElement).setPointerCapture(e.pointerId);
  };
  const onSplitterMove = (e: React.PointerEvent<HTMLDivElement>) => {
    if (!splitterDrag.current) return;
    const dy = e.clientY - splitterDrag.current.y; // drag down = grow top pane
    const next = Math.min(
      Math.max(100, splitterDrag.current.h + dy),
      Math.max(160, window.innerHeight - 220),
    );
    setFilePaneHeight(next);
  };
  const onSplitterUp = (e: React.PointerEvent<HTMLDivElement>) => {
    if (!splitterDrag.current) return;
    splitterDrag.current = null;
    (e.target as HTMLElement).releasePointerCapture(e.pointerId);
    try { localStorage.setItem("relay_file_pane_height", String(filePaneHeight)); }
    catch { /* ignore */ }
  };

  const setTabDirty = useCallback((tabId: string, dirty: boolean) => {
    setOpenTabs((tabs) => {
      const idx = tabs.findIndex((t) => t.tabId === tabId);
      // Bail out to the previous reference when nothing actually changed —
      // returning a new array here forces React to re-render App, which
      // in a large tree (chat history + editor) adds up fast when the
      // dirty state is being reported on every parent re-render.
      if (idx === -1 || tabs[idx].dirty === dirty) return tabs;
      const next = tabs.slice();
      next[idx] = { ...next[idx], dirty };
      return next;
    });
  }, []);

  // Diagnostics is a global UI preference: when on, every conversation bubble
  // shows its timestamp; agent bubbles also show token usage if the message
  // carries ark-style metadata.
  const [diagnostics, setDiagnostics] = useState<boolean>(() => {
    try { return localStorage.getItem("relay_diagnostics") === "1"; }
    catch { return false; }
  });
  useEffect(() => {
    try { localStorage.setItem("relay_diagnostics", diagnostics ? "1" : "0"); }
    catch { /* ignore */ }
  }, [diagnostics]);

  // Drag-and-drop file uploads. HTML drag events fire on every nested child,
  // so we use a counter (not a boolean) to know when the cursor has actually
  // left the window vs. just crossed into a child element.
  const [isDraggingFile, setIsDraggingFile] = useState(false);
  const dragDepth = useRef(0);
  const [dropUploading, setDropUploading] = useState(false);

  /// Opt-out check: nested regions (like the file browser, which has its
  /// own drop targets and runs its own upload) mark themselves with
  /// `data-no-attach-drop` so this top-level handler ignores the event.
  /// Without this, dragenter into the file browser bumps `dragDepth`,
  /// the inner panel's `stopPropagation` swallows the matching drop, and
  /// the "Drop to attach" overlay sticks until the user reloads.
  const isInsideAttachOptOut = (e: DragEvent<HTMLDivElement>): boolean => {
    const target = e.target as HTMLElement | null;
    return !!target?.closest?.("[data-no-attach-drop]");
  };

  const handleDragEnter = useCallback((e: DragEvent<HTMLDivElement>) => {
    // Only react to OS drags that actually carry files. Ignore text/element
    // drags happening inside the page.
    if (!e.dataTransfer?.types?.includes("Files")) return;
    if (isInsideAttachOptOut(e)) return;
    e.preventDefault();
    dragDepth.current += 1;
    setIsDraggingFile(true);
  }, []);

  const handleDragOver = useCallback((e: DragEvent<HTMLDivElement>) => {
    if (!e.dataTransfer?.types?.includes("Files")) return;
    if (isInsideAttachOptOut(e)) return;
    // preventDefault on dragover is what tells the browser this element is a
    // valid drop target — otherwise drop never fires.
    e.preventDefault();
    e.dataTransfer.dropEffect = "copy";
  }, []);

  const handleDragLeave = useCallback((e: DragEvent<HTMLDivElement>) => {
    if (!e.dataTransfer?.types?.includes("Files")) return;
    if (isInsideAttachOptOut(e)) return;
    dragDepth.current = Math.max(0, dragDepth.current - 1);
    if (dragDepth.current === 0) setIsDraggingFile(false);
  }, []);

  const handleDrop = useCallback(async (e: DragEvent<HTMLDivElement>) => {
    if (!e.dataTransfer?.types?.includes("Files")) return;
    if (isInsideAttachOptOut(e)) {
      // The inner handler ran its own upload via stopPropagation. Just
      // reset our overlay state in case the user dragged through the
      // attach zone on the way in.
      dragDepth.current = 0;
      setIsDraggingFile(false);
      return;
    }
    e.preventDefault();
    dragDepth.current = 0;
    setIsDraggingFile(false);
    const files = e.dataTransfer.files;
    if (!files || files.length === 0) return;
    setDropUploading(true);
    try {
      await relay.uploadChatFiles(files, relay.activeSessionId);
    } finally {
      setDropUploading(false);
    }
  }, [relay.activeSessionId, relay.uploadChatFiles]);

  const handleAgentSelect = (agentName: string) => {
    // If we're already in a session, leave it first so the connect
    // request routes through the lobby operator instead of being
    // delivered to the current session's agent as a literal message.
    // The WS handler processes leave_session before text_input, so by
    // the time the connect request is parsed, active_session_id is
    // null and the lobby fast-path picks it up.
    if (relay.activeSessionId) {
      relay.leaveSession();
    }
    relay.sendMessage(`connect me to ${agentName}`);
  };

  const inSession = relay.activeSessionId !== null;

  // The file-browser panel is offered when the active session is ark-backed
  // (workspace always available there) or bound to an ark project. Other
  // providers have no filesystem to show.
  const activeSession = relay.sessions.find((s) => s.session_id === relay.activeSessionId) ?? null;
  const activeAgent = relay.agents.find((a) => a.agent_id === activeSession?.agent_id) ?? null;
  const isArkAgent = activeAgent?.llm_provider === "ark";
  const showFileBrowserAvailable = !!activeSession && (isArkAgent || !!activeSession.project_id);

  // All labels across the user's full session history (server-side, not
  // limited to the 20 most-recent sessions currently in state).
  const allLabels = relay.allLabels;

  // Resolve `project_id` → name for chip rendering and search.
  const projectsById = new Map(relay.projects.map((p) => [p.id, p]));
  const projectNameOf = (sessionProjectId?: string | null) =>
    sessionProjectId ? projectsById.get(sessionProjectId)?.name ?? null : null;

  // Label/project filters also run server-side; re-applying them here
  // just keeps the list honest while a refetch is in flight. Search is
  // the server's alone: it ranks by relevance and matches message text
  // the client never sees, so filtering again here would hide results.
  const filteredSessions = relay.sessions.filter((s) => {
    if (labelFilter && !s.labels?.includes(labelFilter)) return false;
    if (projectFilter && s.project_id !== projectFilter) return false;
    return true;
  });

  // Filter-dropdown option lists come from the server-computed facets
  // endpoint — distinct labels + project_ids across ALL of the user's
  // sessions, not just the 20-most-recent slice we've loaded. Without
  // this, rare labels/projects that live on older sessions would drop
  // out of the picker and become effectively unreachable. The current
  // filter value is force-added even if it isn't in the returned set,
  // so the user can always dismiss it.
  const labelsInUse = (() => {
    const seen = new Set<string>(relay.sessionFacets.labels);
    if (labelFilter) seen.add(labelFilter);
    return Array.from(seen).sort();
  })();
  const projectsInUse = (() => {
    const seen = new Set<string>(relay.sessionFacets.projectIds);
    if (projectFilter) seen.add(projectFilter);
    return Array.from(seen)
      .map((id) => ({ value: id, label: projectNameOf(id) ?? id }))
      .sort((a, b) => a.label.localeCompare(b.label));
  })();

  // Debounced server-side refetch so sessions outside the 20-most-recent
  // cap remain findable when searching or filtering.
  useEffect(() => {
    const timer = setTimeout(() => {
      relay.fetchSessions({
        search: sessionSearch,
        label: labelFilter ?? undefined,
        project: projectFilter ?? undefined,
      });
    }, 250);
    return () => clearTimeout(timer);
  }, [sessionSearch, labelFilter, projectFilter, relay.fetchSessions]);

  // Global keyboard shortcuts: "/" focuses search, "m" focuses message input,
  // Escape blurs the current text field.
  useEffect(() => {
    const handler = (e: globalThis.KeyboardEvent) => {
      const target = e.target as HTMLElement | null;
      const tag = target?.tagName;
      // CodeMirror (and any other rich editor) renders into a
      // contenteditable div rather than an <input>/<textarea>, so the
      // tag check alone isn't enough — `isContentEditable` covers it
      // (and nested elements within an editable region).
      const inField =
        tag === "INPUT" || tag === "TEXTAREA" || tag === "SELECT" ||
        target?.isContentEditable === true;

      if (e.key === "Escape" && inField) {
        e.preventDefault();
        target?.blur();
        return;
      }

      if (e.metaKey || e.ctrlKey || e.altKey) return;
      if (inField) return;

      if (e.key === "/") {
        e.preventDefault();
        searchRef.current?.focus();
      } else if (e.key === "m" || e.key === "M") {
        const el = document.querySelector<HTMLTextAreaElement>("[data-message-input]");
        if (el) {
          e.preventDefault();
          el.focus();
        }
      }
    };
    document.addEventListener("keydown", handler);
    return () => document.removeEventListener("keydown", handler);
  }, []);

  // Close menu when clicking outside
  useEffect(() => {
    const handler = (e: MouseEvent) => {
      // Rows live in two lists (Starred and Sessions); a press anywhere
      // outside both closes the open menu.
      if (!(e.target as Element | null)?.closest?.("[data-session-list]")) {
        setMenuOpenId(null);
        setConfirmingDeleteId(null);
      }
    };
    if (menuOpenId) document.addEventListener("mousedown", handler);
    return () => document.removeEventListener("mousedown", handler);
  }, [menuOpenId]);

  const handleRenameSubmit = useCallback((sessionId: string) => {
    if (renameValue.trim()) {
      relay.renameSession(sessionId, renameValue.trim());
    }
    setRenamingId(null);
    setRenameValue("");
  }, [renameValue, relay]);

  const handleSessionRenameSubmit = useCallback(() => {
    if (sessionRenameValue.trim() && relay.activeSessionId) {
      relay.renameSession(relay.activeSessionId, sessionRenameValue.trim());
    }
    setRenamingSession(false);
    setSessionRenameValue("");
  }, [sessionRenameValue, relay]);

  const handleAddLabel = useCallback(() => {
    if (labelInputValue.trim() && relay.activeSessionId) {
      const newLabels = [...relay.activeSessionLabels, labelInputValue.trim()];
      relay.updateSessionLabels(relay.activeSessionId, newLabels);
      setLabelInputValue("");
    }
  }, [labelInputValue, relay]);

  const handleRemoveLabel = useCallback((label: string) => {
    if (relay.activeSessionId) {
      const newLabels = relay.activeSessionLabels.filter((l) => l !== label);
      relay.updateSessionLabels(relay.activeSessionId, newLabels);
    }
  }, [relay]);

  // One sidebar row. `list` keys the row's menu/rename state, since a
  // starred session appears in both the Starred and Sessions lists.
  // `showStar` keeps a starred row's star visible without hover.
  const renderSessionRow = (s: Session, list: "starred" | "all", showStar: boolean) => {
    const rowKey = `${list}:${s.session_id}`;
    return (
    <div key={rowKey} className="group relative">
      {renamingId === rowKey ? (
        <form
          onSubmit={(e) => { e.preventDefault(); handleRenameSubmit(s.session_id); }}
          className="px-3 py-2"
        >
          <input
            autoFocus
            value={renameValue}
            onChange={(e) => setRenameValue(e.target.value)}
            onBlur={() => handleRenameSubmit(s.session_id)}
            onKeyDown={(e) => { if (e.key === "Escape") { setRenamingId(null); setRenameValue(""); } }}
            className="w-full bg-gray-800 border border-gray-600 rounded px-2 py-1 text-sm
                       text-gray-200 focus:outline-none focus:border-blue-500"
            placeholder="Session name..."
          />
        </form>
      ) : (
        <button
          onClick={() => { setMenuOpenId(null); relay.resumeSession(s.session_id); }}
          className={`w-full text-left px-3 py-2 pr-14 rounded-lg text-sm transition-colors ${
            relay.activeSessionId === s.session_id
              ? "bg-emerald-900/40 text-emerald-300 ring-1 ring-emerald-800 session-active"
              : "hover:bg-gray-800 text-gray-300"
          }`}
        >
          <div className="font-medium flex items-center gap-2">
            {s.status === "processing" ? (
              <span className="w-2 h-2 rounded-full flex-shrink-0 status-dot session-processing-dot bg-amber-500" />
            ) : s.has_unread ? (
              <span className="w-2 h-2 rounded-full bg-blue-500 flex-shrink-0 status-dot" />
            ) : null}
            {s.name || s.agent_name}
          </div>
          <div className="text-xs text-gray-500">
            {s.agent_name} &middot; {s.status}
          </div>
          {((s.labels && s.labels.length > 0) || projectNameOf(s.project_id)) && (
            <div className="flex flex-wrap gap-1 mt-1">
              {projectNameOf(s.project_id) && (
                <span
                  className="text-[10px] px-1.5 py-0 rounded-full
                             bg-blue-900/40 border border-blue-800/60 text-blue-300"
                  title="Project"
                >
                  {projectNameOf(s.project_id)}
                </span>
              )}
              {s.labels?.map((label) => (
                <span
                  key={label}
                  className="text-[10px] px-1.5 py-0 rounded-full bg-gray-800 text-gray-500"
                >
                  {label}
                </span>
              ))}
            </div>
          )}
          {s.match ? (
            <div className="text-xs text-gray-500 mt-0.5 line-clamp-3 session-match">
              <span className="text-gray-600">{s.match.role === "user" ? "You: " : `${s.agent_name}: `}</span>
              {s.match.segments.map((seg, i) =>
                seg.hit ? (
                  <mark key={i} className="session-match-hit">{seg.text}</mark>
                ) : (
                  <span key={i}>{seg.text}</span>
                ),
              )}
            </div>
          ) : s.summary && (
            <div className="text-xs text-gray-600 mt-0.5 line-clamp-2">
              {s.summary}
            </div>
          )}
        </button>
      )}

      {/* Kebab menu */}
      {renamingId !== rowKey && (
        <button
          onClick={(e) => { e.stopPropagation(); relay.setStarred(s.session_id, !s.starred); }}
          className={`absolute right-8 top-3 p-0.5 rounded transition-opacity session-star ${
            s.starred && showStar
              ? "opacity-100 session-star-on"
              : "opacity-0 group-hover:opacity-100 text-gray-600 hover:text-gray-400"
          } ${s.starred ? "session-star-on" : ""}`}
          title={s.starred ? "Unstar" : "Star"}
          aria-label={s.starred ? "Unstar session" : "Star session"}
        >
          <svg xmlns="http://www.w3.org/2000/svg" className="w-4 h-4" viewBox="0 0 24 24"
               fill={s.starred ? "currentColor" : "none"} stroke="currentColor" strokeWidth="2"
               strokeLinejoin="round">
            <path d="M12 3.5l2.6 5.3 5.9.9-4.3 4.1 1 5.8L12 16.9l-5.2 2.7 1-5.8L3.5 9.7l5.9-.9z" />
          </svg>
        </button>
      )}

      {renamingId !== rowKey && (
        <div className="absolute right-2 top-3">
          <button
            onClick={(e) => {
              e.stopPropagation();
              setMenuOpenId(menuOpenId === rowKey ? null : s.session_id);
              setConfirmingDeleteId(null);
            }}
            className="opacity-0 group-hover:opacity-100 transition-opacity
                       text-gray-600 hover:text-gray-400 p-0.5 rounded"
            title="Session options"
          >
            <svg xmlns="http://www.w3.org/2000/svg" className="w-4 h-4" viewBox="0 0 16 16" fill="currentColor">
              <circle cx="8" cy="3" r="1.5" />
              <circle cx="8" cy="8" r="1.5" />
              <circle cx="8" cy="13" r="1.5" />
            </svg>
          </button>

          {menuOpenId === rowKey && (
            <div className="absolute right-0 top-6 z-50 bg-gray-800 border border-gray-700
                            rounded-lg shadow-lg py-1 w-44 dropdown-menu">
              <button
                onClick={(e) => {
                  e.stopPropagation();
                  relay.setStarred(s.session_id, !s.starred);
                  setMenuOpenId(null);
                }}
                className="w-full text-left px-3 py-1.5 text-sm text-gray-300
                           hover:bg-gray-700 transition-colors"
              >
                {s.starred ? "Unstar" : "Star"}
              </button>
              <button
                onClick={(e) => {
                  e.stopPropagation();
                  setRenamingId(rowKey);
                  setRenameValue(s.name || "");
                  setMenuOpenId(null);
                }}
                className="w-full text-left px-3 py-1.5 text-sm text-gray-300
                           hover:bg-gray-700 transition-colors"
              >
                Rename
              </button>
              <button
                onClick={async (e) => {
                  e.stopPropagation();
                  // For ark sessions, copy the ark server-side
                  // session id (useful for cron entries and
                  // `post_to_session`). Otherwise fall back to
                  // Relay's internal id.
                  const id =
                    s.provider_state?.ark ?? s.session_id;
                  const ok = await copyToClipboard(id);
                  if (ok) {
                    // Flash "Copied" for a beat before closing
                    // so the user actually sees the feedback —
                    // otherwise the menu vanishes and the button
                    // looks like it did nothing.
                    setCopiedSessionId(s.session_id);
                    setTimeout(() => {
                      setCopiedSessionId(null);
                      setMenuOpenId(null);
                    }, 800);
                  } else {
                    setMenuOpenId(null);
                  }
                }}
                className="w-full text-left px-3 py-1.5 text-sm text-gray-300
                           hover:bg-gray-700 transition-colors"
              >
                {copiedSessionId === s.session_id ? "Copied ✓" : "Copy Session ID"}
              </button>
              {/* Only ark sessions have a project concept —
                  hide the item entirely for non-ark rows so
                  users aren't left wondering why it's
                  disabled. */}
              {relay.agents.find((a) => a.agent_id === s.agent_id)?.llm_provider === "ark" && (
                <button
                  onClick={(e) => {
                    e.stopPropagation();
                    setSettingProjectSessionId(s.session_id);
                    setMenuOpenId(null);
                  }}
                  className="w-full text-left px-3 py-1.5 text-sm text-gray-300
                             hover:bg-gray-700 transition-colors"
                >
                  Set project…
                </button>
              )}
              {confirmingDeleteId === rowKey ? (
                <div className="px-3 py-1.5 flex items-center gap-2">
                  <button
                    onClick={(e) => {
                      e.stopPropagation();
                      relay.deleteSession(s.session_id);
                      setMenuOpenId(null);
                      setConfirmingDeleteId(null);
                    }}
                    className="text-xs text-red-400 hover:text-red-300 font-medium"
                  >
                    Confirm
                  </button>
                  <button
                    onClick={(e) => {
                      e.stopPropagation();
                      setConfirmingDeleteId(null);
                    }}
                    className="text-xs text-gray-500 hover:text-gray-300"
                  >
                    Cancel
                  </button>
                </div>
              ) : (
                <button
                  onClick={(e) => {
                    e.stopPropagation();
                    setConfirmingDeleteId(rowKey);
                  }}
                  className="w-full text-left px-3 py-1.5 text-sm text-red-400
                             hover:bg-gray-700 transition-colors"
                >
                  Delete
                </button>
              )}
            </div>
          )}
        </div>
      )}
    </div>
    );
  };

  // Drag-to-reorder for the Starred list: the row being dragged, and
  // the row it's hovering over (drawn with a drop line).
  const [dragStarId, setDragStarId] = useState<string | null>(null);
  const [dragOverStarId, setDragOverStarId] = useState<string | null>(null);
  const dropStarred = (targetId: string) => {
    const ids = relay.starredSessions.map((x) => x.session_id);
    const from = dragStarId ? ids.indexOf(dragStarId) : -1;
    const to = ids.indexOf(targetId);
    setDragStarId(null);
    setDragOverStarId(null);
    if (from < 0 || to < 0 || from === to) return;
    const [moved] = ids.splice(from, 1);
    ids.splice(to, 0, moved);
    relay.reorderStarred(ids);
  };

  return (
    <div
      className="h-screen flex relative"
      onDragEnter={handleDragEnter}
      onDragOver={handleDragOver}
      onDragLeave={handleDragLeave}
      onDrop={handleDrop}
    >
      {isDraggingFile && (
        <div
          className="absolute inset-0 z-[100] pointer-events-none
                     flex items-center justify-center
                     bg-blue-500/10 border-4 border-dashed border-blue-400 rounded-lg"
        >
          <div className="px-6 py-4 rounded-lg bg-gray-900/90 border border-blue-400
                          text-blue-300 text-sm font-medium shadow-xl">
            Drop file to attach
          </div>
        </div>
      )}
      {dropUploading && !isDraggingFile && (
        <div className="absolute top-2 right-2 z-[100] px-3 py-1 rounded
                        bg-gray-900/90 border border-gray-700 text-xs text-gray-300">
          Uploading…
        </div>
      )}
      {/* Sidebar */}
      <aside className="w-64 border-r border-gray-800 flex flex-col gap-6 p-4 bg-gray-900/50 overflow-y-auto">
        <div className="flex items-center justify-between">
          <div>
            <h1 className="text-lg font-bold tracking-tight">Relay</h1>
            <p className="text-xs text-gray-500">
              {inSession ? `Session with ${relay.activeAgentName}` : "Lobby"}
            </p>
          </div>
          <div className="flex items-center gap-1">
            <button
              onClick={() => setShowProjects(true)}
              className="text-gray-500 hover:text-gray-300 transition-colors p-1"
              title="Projects"
            >
              <svg xmlns="http://www.w3.org/2000/svg" className="w-5 h-5" viewBox="0 0 20 20" fill="currentColor">
                <path d="M2 5a2 2 0 012-2h3.586a1 1 0 01.707.293l1.121 1.121A2 2 0 0010.828 5H16a2 2 0 012 2v6a2 2 0 01-2 2H4a2 2 0 01-2-2V5z" />
              </svg>
            </button>
            <button
              onClick={() => setShowSettings(true)}
              className="text-gray-500 hover:text-gray-300 transition-colors p-1 settings-icon"
              title="Agent Management"
            >
              <svg xmlns="http://www.w3.org/2000/svg" className="w-5 h-5 gear-icon" viewBox="0 0 20 20" fill="currentColor">
                <path fillRule="evenodd" d="M11.49 3.17c-.38-1.56-2.6-1.56-2.98 0a1.532 1.532 0 01-2.286.948c-1.372-.836-2.942.734-2.106 2.106.54.886.061 2.042-.947 2.287-1.561.379-1.561 2.6 0 2.978a1.532 1.532 0 01.947 2.287c-.836 1.372.734 2.942 2.106 2.106a1.532 1.532 0 012.287.947c.379 1.561 2.6 1.561 2.978 0a1.533 1.533 0 012.287-.947c1.372.836 2.942-.734 2.106-2.106a1.533 1.533 0 01.947-2.287c1.561-.379 1.561-2.6 0-2.978a1.532 1.532 0 01-.947-2.287c.836-1.372-.734-2.942-2.106-2.106a1.532 1.532 0 01-2.287-.947zM10 13a3 3 0 100-6 3 3 0 000 6z" clipRule="evenodd" />
              </svg>
              <span className="pixel-gear">*</span>
            </button>
          </div>
        </div>

        <StatusOrb
          activeSpeaker={relay.activeSpeaker}
          displayName={relay.activeAgentName ?? undefined}
          status={relay.status}
          connected={relay.connected}
        />

        {relay.connected && inSession && (
          <button
            onClick={() => relay.leaveSession()}
            className="bg-amber-700 hover:bg-amber-600 rounded-lg px-4 py-2 text-sm
                       font-medium transition-colors"
          >
            Back to Lobby
          </button>
        )}

        {/* Agent selector */}
        {relay.connected && (
          <AgentSelector
            agents={relay.agents}
            activeSpeaker={relay.activeSpeaker}
            onSelect={handleAgentSelect}
            disabled={false}
            onCreateChat={(agent) => setCreateChatAgent(agent)}
            onEndpointCheck={(agent) => setEndpointCheckAgent(agent)}
          />
        )}

        {/* Starred sessions: all of them, in the user's order. Pinned
            above the filters (which apply to the Sessions list only).
            Collapsible; drag a row onto another to reorder. */}
        {relay.connected && relay.starredSessions.length > 0 && (
          <div className="space-y-2">
            <button
              onClick={toggleStarredCollapsed}
              className="w-full flex items-center gap-2 px-1 text-left"
              aria-expanded={!starredCollapsed}
            >
              <h3 className="text-xs font-semibold text-gray-500 uppercase tracking-wider section-label">
                Starred
              </h3>
              <span className="text-xs text-gray-600">{relay.starredSessions.length}</span>
              {starredCollapsed && relay.starredSessions.some((x) => x.has_unread) && (
                <span className="w-2 h-2 rounded-full bg-blue-500 flex-shrink-0 status-dot" />
              )}
              <span className="ml-auto text-gray-600 text-xs">{starredCollapsed ? "▸" : "▾"}</span>
            </button>
            {!starredCollapsed && (
              <div className="space-y-1" data-session-list>
                {relay.starredSessions.map((s) => (
                  <div
                    key={s.session_id}
                    draggable={renamingId !== `starred:${s.session_id}`}
                    onDragStart={(e) => {
                      setDragStarId(s.session_id);
                      e.dataTransfer.effectAllowed = "move";
                      e.dataTransfer.setData("text/plain", s.session_id);
                    }}
                    onDragOver={(e) => {
                      if (!dragStarId) return;
                      e.preventDefault();
                      if (dragOverStarId !== s.session_id) setDragOverStarId(s.session_id);
                    }}
                    onDragLeave={() => {
                      if (dragOverStarId === s.session_id) setDragOverStarId(null);
                    }}
                    onDrop={(e) => { e.preventDefault(); dropStarred(s.session_id); }}
                    onDragEnd={() => { setDragStarId(null); setDragOverStarId(null); }}
                    className={`rounded-lg ${dragStarId === s.session_id ? "opacity-40" : ""} ${
                      dragOverStarId === s.session_id && dragStarId !== s.session_id
                        ? "session-drop-target"
                        : ""
                    }`}
                  >
                    {renderSessionRow(s, "starred", false)}
                  </div>
                ))}
              </div>
            )}
          </div>
        )}

        {/* Session filters. Two compact dropdowns — Project + Label —
            each pulling from the set of values actually in use across
            the loaded session list. Only rendered when there's
            something to filter on. Filters compose with AND semantics. */}
        {relay.connected && (projectsInUse.length > 0 || labelsInUse.length > 0) && (
          <div className="flex flex-wrap items-center gap-1.5 px-1">
            {projectsInUse.length > 0 && (
              <FilterMenu
                title="Project"
                options={projectsInUse}
                value={projectFilter}
                onChange={setProjectFilter}
              />
            )}
            {labelsInUse.length > 0 && (
              <FilterMenu
                title="Label"
                options={labelsInUse.map((l) => ({ value: l, label: l }))}
                value={labelFilter}
                onChange={setLabelFilter}
              />
            )}
          </div>
        )}

        {/* Session list. Show the header + search whenever there's at
            least one session OR the user has an active search / label
            filter — otherwise a search that returns zero results would
            hide the search box itself, leaving no way to clear it. */}
        {relay.connected && (relay.sessions.length > 0 || sessionSearch || labelFilter || projectFilter) && (
          <div className="space-y-2">
            <div className="flex items-center gap-2 px-1">
              <h3 className="text-xs font-semibold text-gray-500 uppercase tracking-wider section-label">
                Sessions
              </h3>
              <div className="flex-1 flex items-center min-w-0">
                <input
                  ref={searchRef}
                  type="text"
                  value={sessionSearch}
                  onChange={(e) => setSessionSearch(e.target.value)}
                  onKeyDown={(e) => { if (e.key === "Escape") { setSessionSearch(""); searchRef.current?.blur(); } }}
                  placeholder="/"
                  className="flex-1 outline-none px-1 py-0.5 min-w-0 text-xs"
                  style={{
                    background: "transparent",
                    border: "none",
                    borderBottom: "1px solid var(--border)",
                    color: "var(--text-secondary)",
                  }}
                />
                {sessionSearch && (
                  <button
                    onClick={() => setSessionSearch("")}
                    className="text-gray-600 hover:text-gray-400 text-xs ml-1"
                  >
                    &times;
                  </button>
                )}
              </div>
            </div>
            {filteredSessions.length === 0 && (
              <div className="px-3 py-2 text-xs text-gray-500 italic">
                No sessions match.
              </div>
            )}
            <div className="space-y-1" data-session-list>
              {filteredSessions.map((s) => renderSessionRow(s, "all", true))}
            </div>
            {relay.sessionsHasMore && (
              <button
                onClick={() => relay.loadMoreSessions()}
                className="w-full text-center px-3 py-1.5 text-xs text-gray-500 hover:text-gray-300 transition-colors"
              >
                Load more
              </button>
            )}
          </div>
        )}

        {/* Logout */}
        <button
          onClick={onLogout}
          className="text-gray-600 hover:text-gray-400 text-xs mt-auto transition-colors"
        >
          Logout
        </button>
      </aside>

      {/* Main conversation area */}
      {/* `min-w-0` here matters once the file editor is open: CodeMirror's
          `.cm-editor` has `min-width: max-content` when wrap is off (= width
          of the longest line). Without min-w-0, the default `min-width: auto`
          on the flex item lets that propagate up and balloon the whole pane.
          Same fix repeats on every flex ancestor down to the editor wrapper. */}
      <main className="flex-1 min-w-0 flex flex-col">
        {/* In-session header bar */}
        {inSession && (
          <div className="flex items-center gap-2 px-4 py-2 border-b border-gray-800 bg-gray-900/50">
            <span className="text-sm font-medium text-gray-300">
              {relay.sessions.find((s) => s.session_id === relay.activeSessionId)?.name
                || relay.activeAgentName}
            </span>

            {/* Session labels */}
            {relay.activeSessionLabels.length > 0 && (
              <div className="flex gap-1">
                {relay.activeSessionLabels.map((label) => (
                  <span
                    key={label}
                    className="text-[10px] px-1.5 py-0 rounded-full bg-gray-800 text-gray-500"
                  >
                    {label}
                  </span>
                ))}
              </div>
            )}

            <div className="ml-auto relative flex items-center gap-1">
              {showFileBrowserAvailable && (
                <button
                  onClick={() => setShowFileBrowser((v) => !v)}
                  className={`p-1 transition-colors ${
                    showFileBrowser ? "text-blue-400" : "text-gray-500 hover:text-gray-300"
                  }`}
                  title="Files"
                >
                  <svg xmlns="http://www.w3.org/2000/svg" className="w-4 h-4" viewBox="0 0 20 20" fill="currentColor">
                    <path d="M2 5a2 2 0 012-2h3.586a1 1 0 01.707.293l1.121 1.121A2 2 0 0010.828 5H16a2 2 0 012 2v6a2 2 0 01-2 2H4a2 2 0 01-2-2V5z" />
                  </svg>
                </button>
              )}
              <button
                onClick={() => setShowSessionMenu(!showSessionMenu)}
                className="text-gray-500 hover:text-gray-300 transition-colors p-1"
                title="Session options"
              >
                <svg xmlns="http://www.w3.org/2000/svg" className="w-4 h-4" viewBox="0 0 16 16" fill="currentColor">
                  <circle cx="8" cy="3" r="1.5" />
                  <circle cx="8" cy="8" r="1.5" />
                  <circle cx="8" cy="13" r="1.5" />
                </svg>
              </button>

              {showSessionMenu && (
                <div className="absolute right-0 top-8 z-50 bg-gray-800 border border-gray-700
                                rounded-lg shadow-lg py-1 w-52 dropdown-menu">
                  <button
                    onClick={() => {
                      setRenamingSession(true);
                      setSessionRenameValue(
                        relay.sessions.find((s) => s.session_id === relay.activeSessionId)?.name || ""
                      );
                      setShowSessionMenu(false);
                    }}
                    className="w-full text-left px-3 py-1.5 text-sm text-gray-300
                               hover:bg-gray-700 transition-colors"
                  >
                    Rename session
                  </button>
                  <button
                    onClick={() => {
                      setEditingLabels(!editingLabels);
                      setShowSessionMenu(false);
                    }}
                    className="w-full text-left px-3 py-1.5 text-sm text-gray-300
                               hover:bg-gray-700 transition-colors"
                  >
                    Manage labels
                  </button>
                  <button
                    onClick={() => setDiagnostics((d) => !d)}
                    className="w-full text-left px-3 py-1.5 text-sm text-gray-300
                               hover:bg-gray-700 transition-colors flex items-center justify-between gap-2"
                  >
                    <span>Diagnostics</span>
                    <span className={`text-xs ${diagnostics ? "text-emerald-400" : "text-gray-500"}`}>
                      {diagnostics ? "✓" : ""}
                    </span>
                  </button>
                  {isArkAgent && (
                    <button
                      onClick={() => {
                        setShowSessionMenu(false);
                        if (relay.activeSessionId) {
                          setCompactError(null);
                          setConfirmingCompactId(relay.activeSessionId);
                        }
                      }}
                      disabled={!!(relay.activeSessionId && relay.compacting[relay.activeSessionId])}
                      className="w-full text-left px-3 py-1.5 text-sm text-gray-300
                                 hover:bg-gray-700 transition-colors disabled:opacity-50
                                 disabled:cursor-not-allowed"
                    >
                      Compact session
                    </button>
                  )}
                </div>
              )}
            </div>
          </div>
        )}

        {/* Rename session inline */}
        {renamingSession && (
          <div className="px-4 py-2 border-b border-gray-800 bg-gray-900/30">
            <form
              onSubmit={(e) => { e.preventDefault(); handleSessionRenameSubmit(); }}
              className="flex gap-2"
            >
              <input
                autoFocus
                value={sessionRenameValue}
                onChange={(e) => setSessionRenameValue(e.target.value)}
                onKeyDown={(e) => { if (e.key === "Escape") setRenamingSession(false); }}
                className="flex-1 bg-gray-800 border border-gray-600 rounded px-2 py-1 text-sm
                           text-gray-200 focus:outline-none focus:border-blue-500"
                placeholder="Session name..."
              />
              <button type="submit" className="text-sm text-blue-400 hover:text-blue-300">Save</button>
              <button type="button" onClick={() => setRenamingSession(false)} className="text-sm text-gray-500 hover:text-gray-300">Cancel</button>
            </form>
          </div>
        )}

        {/* Label editor inline */}
        {editingLabels && inSession && (
          <div className="px-4 py-2 border-b border-gray-800 bg-gray-900/30">
            <div className="flex flex-wrap gap-1 mb-2">
              {relay.activeSessionLabels.map((label) => (
                <span
                  key={label}
                  className="inline-flex items-center gap-1 text-xs px-2 py-0.5 rounded-full
                             bg-blue-600/20 text-blue-400"
                >
                  {label}
                  <button
                    onClick={() => handleRemoveLabel(label)}
                    className="hover:text-blue-200"
                  >
                    &times;
                  </button>
                </span>
              ))}
            </div>
            <form
              onSubmit={(e) => { e.preventDefault(); handleAddLabel(); }}
              className="flex gap-2"
            >
              <input
                autoFocus
                value={labelInputValue}
                onChange={(e) => setLabelInputValue(e.target.value)}
                onKeyDown={(e) => { if (e.key === "Escape") setEditingLabels(false); }}
                className="flex-1 bg-gray-800 border border-gray-600 rounded px-2 py-1 text-sm
                           text-gray-200 focus:outline-none focus:border-blue-500"
                placeholder="Add a label..."
              />
              <button type="submit" className="text-sm text-blue-400 hover:text-blue-300">Add</button>
              <button type="button" onClick={() => setEditingLabels(false)} className="text-sm text-gray-500 hover:text-gray-300">Done</button>
            </form>
            {/* Existing labels as quick-add suggestions */}
            {(() => {
              const suggestions = allLabels.filter((l) => !relay.activeSessionLabels.includes(l));
              if (suggestions.length === 0) return null;
              return (
                <div className="flex flex-wrap gap-1 mt-2">
                  {suggestions.map((label) => (
                    <button
                      key={label}
                      onClick={() => {
                        if (relay.activeSessionId) {
                          relay.updateSessionLabels(relay.activeSessionId, [...relay.activeSessionLabels, label]);
                        }
                      }}
                      className="inline-flex items-center gap-1 text-xs px-2 py-0.5 rounded-full
                                 bg-gray-800 text-gray-500 hover:bg-gray-700 hover:text-gray-300
                                 transition-colors"
                    >
                      + {label}
                    </button>
                  ))}
                </div>
              );
            })()}
          </div>
        )}

        {/* Top split: file tab bar + active editor. Only renders when files
            are open. Conversation lives below — always visible — so the
            user can chat and watch a file at the same time. */}
        {inSession && openTabs.length > 0 && (
          <div
            className="flex flex-col flex-shrink-0 min-h-0 min-w-0 border-b border-gray-800"
            style={{ height: `${filePaneHeight}px` }}
          >
            <div className="flex border-b border-gray-800 bg-gray-900/40 text-xs overflow-x-auto flex-shrink-0">
              {openTabs.map((t) => {
                const filename = t.path.split("/").pop() || t.path;
                const active = activeTabId === t.tabId;
                return (
                  <div
                    key={t.tabId}
                    className={`flex items-center border-r border-gray-800 flex-shrink-0 ${
                      active ? "bg-gray-950 text-gray-100" : "text-gray-400 hover:text-gray-200"
                    }`}
                  >
                    <button
                      onClick={() => setActiveTabId(t.tabId)}
                      className="pl-3 pr-1 py-2 flex items-center gap-1.5"
                      title={t.path}
                    >
                      {t.dirty && <span className="w-1.5 h-1.5 rounded-full bg-amber-400" aria-label="unsaved" />}
                      <span className="font-mono">{filename}</span>
                    </button>
                    <button
                      onClick={() => closeFileTab(t.tabId)}
                      className="px-2 py-2 text-gray-500 hover:text-red-400"
                      title="Close tab"
                    >
                      ×
                    </button>
                  </div>
                );
              })}
            </div>
            <div className="flex-1 min-h-0 min-w-0 flex flex-col">
              {/* Every open tab stays mounted and inactive ones are only
                  hidden, so switching tabs keeps the draft, scroll and undo
                  history, and background tabs still see file changes. */}
              {openTabs.map((t) => (
                <div
                  key={t.tabId}
                  className={activeTabId === t.tabId ? "flex-1 min-h-0 min-w-0 flex flex-col" : "hidden"}
                >
                  <FileEditorTab
                    kind={t.kind}
                    targetId={t.targetId}
                    path={t.path}
                    server={t.server}
                    scope={t.scope}
                    fileChanges={relay.fileChanges}
                    connected={relay.connected}
                    tabId={t.tabId}
                    onDirtyChange={setTabDirty}
                  />
                </div>
              ))}
            </div>
          </div>
        )}

        {/* Splitter — only present when files are open. Drag down/up to
            redistribute vertical space between the file pane and the
            conversation. The visible band sits between two contrast lines
            with a small grip in the middle so it reads as a real handle
            instead of the previous near-invisible 1px sliver. */}
        {inSession && openTabs.length > 0 && (
          <div
            onPointerDown={onSplitterDown}
            onPointerMove={onSplitterMove}
            onPointerUp={onSplitterUp}
            onPointerCancel={onSplitterUp}
            className="group h-2.5 flex-shrink-0 cursor-row-resize
                       bg-gray-800/70 border-y border-gray-700/80
                       hover:bg-blue-500/30 active:bg-blue-500/50
                       flex items-center justify-center"
            title="Drag to resize"
          >
            <span className="w-10 h-0.5 rounded-full bg-gray-500 group-hover:bg-blue-300 transition-colors" />
          </div>
        )}

        {/* Conversation pane — always rendered at the bottom of `main`. */}
        <div className="flex-1 flex flex-col min-h-0">
          <ConversationLog
            lobbyMessages={relay.lobbyMessages}
            sessionMessages={relay.sessionMessages}
            activeSessionId={relay.activeSessionId}
            activeAgentName={relay.activeAgentName}
            diagnostics={diagnostics}
            onOpenAttachment={(att) => {
              if (!att.kind || !att.scope || !att.path) return;
              if (att.kind === "project") {
                openFileTab("project", att.scope, att.path, att.server ?? undefined, att.scope);
                return;
              }
              // Workspace files are addressed by Relay agent_id; scope is
              // the ark agent name.
              const agent = relay.agents.find((a) => {
                const arkName = (a.llm_model ?? "").replace(/^ark:/, "");
                return arkName === att.scope;
              });
              if (!agent) return;
              openFileTab(
                "workspace",
                agent.agent_id,
                att.path,
                agent.llm_base_url ?? undefined,
                att.scope,
              );
            }}
          />
          {isArkAgent && <AgentActivityStrip activities={relay.activities} />}
          {relay.activeSessionId && relay.compacting[relay.activeSessionId] && (
            <div className="px-4 py-1.5 border-t border-amber-900/40 bg-amber-950/40">
              <span className="inline-flex items-center gap-2 text-[11px] font-mono text-amber-200">
                <span className="inline-flex items-end gap-0.5">
                  {[0, 1, 2].map((i) => (
                    <span
                      key={i}
                      className="block w-1 h-1 rounded-full bg-amber-400"
                      style={{
                        animation: "dotPulse 0.9s ease-in-out infinite",
                        animationDelay: `${i * 0.15}s`,
                      }}
                    />
                  ))}
                </span>
                Compacting session
                {(() => {
                  const c = relay.compacting[relay.activeSessionId!];
                  if (c?.inputTokens && c?.contextWindow) {
                    const pct = Math.round((c.inputTokens / c.contextWindow) * 100);
                    return <> · context was {pct}% full</>;
                  }
                  return null;
                })()}
              </span>
            </div>
          )}
          {(() => {
            // Show Stop while an ark turn is in flight on the active
            // session. Detected off the last message being a
            // streaming agent bubble — a robust signal that mirrors
            // what the user sees (thinking dots) and doesn't depend
            // on the coarser `status` state which can lag.
            const sessId = relay.activeSessionId;
            const activeAgent = sessId
              ? relay.agents.find((a) =>
                  a.agent_id === relay.sessions.find(
                    (s) => s.session_id === sessId,
                  )?.agent_id,
                )
              : null;
            const lastMsg = relay.sessionMessages[relay.sessionMessages.length - 1];
            const busy =
              !!sessId
              && activeAgent?.llm_provider === "ark"
              && !!lastMsg?.streaming;
            // Chat-origin uploads scoped to the current session.
            // Strip lives directly above the input so users find it
            // where they initiated the upload.
            const chatUploads = relay.uploads.filter(
              (u) => u.origin === "chat" && u.sessionId === (sessId ?? undefined),
            );
            return (
              <>
                <UploadProgressStrip
                  uploads={chatUploads}
                  onCancel={relay.cancelUpload}
                  onDismiss={relay.dismissUpload}
                />
                {relay.isLiveMode && (
                  <LiveModeControls
                    onCapture={(data, format) => relay.sendAudio(data, format)}
                    onLocalText={(text) => relay.sendMessage(text)}
                    onBargeIn={relay.sendInterrupt}
                    sttStream={{
                      start: relay.sendSttStreamStart,
                      audio: relay.sendSttStreamAudio,
                      stop: relay.sendSttStreamStop,
                      onEnd: relay.onSttStreamEnd,
                    }}
                    disabled={!relay.connected}
                  />
                )}
                <TextInput
                  onSend={relay.sendMessage}
                  disabled={
                    !relay.connected
                    || !!(relay.activeSessionId && relay.compacting[relay.activeSessionId])
                  }
                  sessionId={relay.activeSessionId}
                  onUpload={(files) => relay.uploadChatFiles(files, sessId)}
                  busy={busy}
                  onStop={busy && sessId
                    ? () => relay.stopSession(sessId)
                    : undefined}
                  leftActions={
                    <button
                      type="button"
                      aria-label={relay.isLiveMode ? "Turn off live mode" : "Turn on live mode"}
                      aria-pressed={relay.isLiveMode}
                      disabled={!relay.connected}
                      onClick={() =>
                        relay.isLiveMode ? relay.exitLiveMode() : relay.enterLiveMode()
                      }
                      title={relay.isLiveMode ? "Live mode on — click to turn off" : "Turn on live mode"}
                      className={
                        "rounded-lg h-9 px-3 transition-colors flex items-center justify-center disabled:opacity-50 " +
                        (relay.isLiveMode
                          ? "bg-red-500 text-white hover:bg-red-400"
                          : "bg-gray-800 text-gray-300 hover:bg-gray-700")
                      }
                    >
                      <svg
                        xmlns="http://www.w3.org/2000/svg"
                        width="16"
                        height="16"
                        viewBox="0 0 20 20"
                        fill="currentColor"
                      >
                        <path d="M7 4a3 3 0 016 0v5a3 3 0 11-6 0V4z" />
                        <path d="M5.5 9.5a.75.75 0 00-1.5 0 6 6 0 005.25 5.954V17h-2a.75.75 0 000 1.5h5.5a.75.75 0 000-1.5h-2v-1.546A6 6 0 0016 9.5a.75.75 0 00-1.5 0 4.5 4.5 0 11-9 0z" />
                      </svg>
                    </button>
                  }
                />
              </>
            );
          })()}
        </div>
      </main>

      {/* Compact-session confirm modal */}
      {confirmingCompactId && (
        <div
          className="fixed inset-0 z-[200] flex items-center justify-center bg-black/60 p-4"
          onClick={() => setConfirmingCompactId(null)}
        >
          <div
            className="w-full max-w-sm bg-gray-900 border border-gray-700 rounded-xl shadow-2xl"
            onClick={(e) => e.stopPropagation()}
          >
            <div className="px-5 py-4 border-b border-gray-800">
              <h3 className="text-sm font-semibold text-gray-100">Compact this session?</h3>
            </div>
            <div className="px-5 py-4 text-xs text-gray-300 leading-relaxed space-y-2">
              <p>
                The agent will summarize the conversation so far. Older
                turns stay visible in the transcript, but the agent will
                only see the summary from the next message on.
              </p>
              {compactError && (
                <p className="text-red-400">{compactError}</p>
              )}
            </div>
            <div className="px-5 py-3 border-t border-gray-800 flex justify-end gap-2">
              <button
                onClick={() => setConfirmingCompactId(null)}
                className="px-3 py-1.5 text-xs text-gray-300 hover:text-white transition-colors"
              >
                Cancel
              </button>
              <button
                onClick={() => {
                  const sid = confirmingCompactId;
                  if (!sid) return;
                  // Close the modal immediately — the ark POST runs the
                  // whole compaction synchronously and doesn't return
                  // until it's done, but the visible UI update we care
                  // about ("compacting…" chip) arrives via the WS event
                  // stream well before that. Fire and forget; if the
                  // POST errors, re-open the modal with the message.
                  setCompactError(null);
                  setConfirmingCompactId(null);
                  relay.compactSession(sid).catch((e) => {
                    setCompactError(String(e instanceof Error ? e.message : e));
                    setConfirmingCompactId(sid);
                  });
                }}
                className="px-3 py-1.5 text-xs bg-amber-700 hover:bg-amber-600
                           text-white rounded transition-colors"
              >
                Compact
              </button>
            </div>
          </div>
        </div>
      )}

      {settingProjectSessionId && (() => {
        const sess = relay.sessions.find((s) => s.session_id === settingProjectSessionId);
        if (!sess) return null;
        const agentForSess = relay.agents.find((a) => a.agent_id === sess.agent_id) ?? null;
        return (
          <SetProjectDialog
            session={sess}
            agent={agentForSess}
            projects={relay.projects}
            onCancel={() => setSettingProjectSessionId(null)}
            onSubmit={async (projectId) => {
              await relay.setSessionProject(sess.session_id, projectId);
              setSettingProjectSessionId(null);
            }}
          />
        );
      })()}

      {/* File browser side panel */}
      {showFileBrowser && showFileBrowserAvailable && activeSession && (
        <FileBrowserPanel
          agentId={activeSession.agent_id}
          agentName={activeSession.agent_name}
          // ark uses the agent's `llm_model` (minus any `ark:` prefix) as
          // its `agent_name` in `workspace_file_changed` events. Pass that
          // through so the panel's scope filter matches what ark sends.
          agentArkName={
            activeAgent?.llm_model
              ? activeAgent.llm_model.replace(/^ark:/, "")
              : activeSession.agent_name
          }
          projectId={activeSession.project_id ?? null}
          projectName={projectNameOf(activeSession.project_id)}
          projectServerId={activeSession.project_server_id ?? null}
          workspaceAvailable={isArkAgent}
          fileChanges={relay.fileChanges}
          onOpenFile={(kind, targetId, path, server) => {
            // Resolve the scope the way the editor tab expects it: ark
            // project ids for project files, the ark `agent_name` for
            // workspace files.
            const scope =
              kind === "project"
                ? targetId
                : (activeAgent?.llm_model
                    ? activeAgent.llm_model.replace(/^ark:/, "")
                    : activeSession.agent_name);
            openFileTab(kind, targetId, path, server, scope);
          }}
          onClose={() => setShowFileBrowser(false)}
          uploads={relay.uploads}
          onUpload={relay.uploadBrowserFiles}
          onCancelUpload={relay.cancelUpload}
          onDismissUpload={relay.dismissUpload}
        />
      )}

      {/* Agent Management modal */}
      {showSettings && (
        <AgentManagement
          agents={relay.agents}
          onClose={() => setShowSettings(false)}
          onAgentsChanged={relay.refreshAgents}
        />
      )}

      {/* Project Manager modal */}
      {showProjects && (
        <ProjectManager
          onClose={() => setShowProjects(false)}
          onChange={relay.refreshProjects}
        />
      )}

      {/* Create chat dialog — launched from the agent kebab. POST /v1/sessions
          + resume the new session_id so the user lands directly in it. */}
      {createChatAgent && (
        <CreateChatDialog
          agent={createChatAgent}
          projects={relay.projects}
          onClose={() => setCreateChatAgent(null)}
          onCreated={(sessionId) => {
            setCreateChatAgent(null);
            relay.fetchSessions();
            relay.resumeSession(sessionId);
          }}
        />
      )}

      {/* Endpoint check dialog — runs the backend diagnostic for this
          agent's LLM endpoint and renders the structured report. */}
      {endpointCheckAgent && (
        <EndpointCheckDialog
          agent={endpointCheckAgent}
          onClose={() => setEndpointCheckAgent(null)}
        />
      )}
    </div>
  );
}

export default App;
