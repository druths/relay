import Combine
import SwiftUI

struct RelayView: View {
    let authService: AuthService
    let themeManager: ThemeManager

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.relayTheme) private var theme
    @State private var relay: RelayViewModel
    @State private var showSettings = false
    @State private var showMenu = false
    @State private var showActivityLog = false
    @State private var showRenameAlert = false
    /// When set, present a confirm alert before closing the named tab —
    /// it has unsaved edits and we don't want to silently drop them.
    @State private var pendingCloseTabId: String? = nil
    /// Dirty tab paths captured when the user leaves a session with
    /// unsaved edits. Set in the `onChange(of: relay.activeSessionId)`
    /// handler and surfaces as a confirm alert. Cleared when the user
    /// confirms discard (which also empties `openFileTabs`) or
    /// cancels (which keeps the tabs — they stay visible across the
    /// session change until the user handles them explicitly).
    @State private var pendingSessionChangeDirtyPaths: [String]? = nil
    @State private var renameSessionId: String?
    @State private var renameText = ""
    @State private var showLabelEditor = false
    @State private var labelInputText = ""
    @State private var menuLabelFilter: String?
    @State private var sidebarLabelFilter: String?
    @State private var menuProjectFilter: String?
    @State private var sidebarProjectFilter: String?
    @State private var sidebarSessionSearch = ""
    @State private var sidebarSearchQuery = ""
    @State private var menuSessionSearch = ""
    @State private var menuSearchQuery = ""
    /// Last-used tab in the iPhone session menu (`MenuTab` raw value).
    @AppStorage("relay_menu_tab") private var menuTabRaw = "starred"
    /// Drag-to-reorder mode for the Starred tab.
    @State private var starredEditMode: EditMode = .inactive
    /// iPad sidebar: Starred section collapsed.
    @AppStorage("relay_sidebar_starred_collapsed") private var sidebarStarredCollapsed = false
    @FocusState private var sidebarSearchFocused: Bool
    /// Global Diagnostics preference: when on, every bubble shows its
    /// timestamp and agent bubbles show context-window / token usage when the
    /// underlying message has metadata attached.
    @AppStorage("relay_diagnostics") private var diagnostics: Bool = false
    @State private var showProjectManager = false
    @State private var showFileBrowser = false
    /// When set, present the Create-chat sheet for this agent. Cleared
    /// after the user finishes (or cancels) — the new session is
    /// resumed from the sheet's onCreated callback.
    @State private var createChatAgent: Agent? = nil
    /// When set, present the Endpoint-check sheet for this agent.
    @State private var endpointCheckAgent: Agent? = nil
    /// When non-nil, present the "Compact this session?" confirm dialog
    /// against this session id. Cleared on confirm / cancel.
    @State private var compactConfirmSessionId: String? = nil
    // Session whose "Set project" dialog is currently open. Set from
    // the sidebar/menu context menu → cleared when the sheet dismisses.
    @State private var setProjectSessionId: String? = nil
    // An in-flight request to open an agent-shared attachment as a
    // full-screen editor sheet — used on iPhone where there's no tab
    // area to route through. iPad uses `openFileTab` directly.
    @State private var attachmentEditorRequest: AttachmentEditorRequest? = nil

    /// Payload for `attachmentEditorRequest`. Identifiable so
    /// `.sheet(item:)` can key its presentation off a fresh instance.
    struct AttachmentEditorRequest: Identifiable {
        let id = UUID()
        let kind: APIClient.FsKind
        let targetId: String
        let path: String
        let server: String?
        let scope: String
    }
    /// Server-side error text from the last compaction trigger, surfaced
    /// as an alert when non-nil.
    @State private var compactError: String? = nil

    /// Per-session file tabs for the iPad central pane. Ephemeral —
    /// cleared whenever the active session changes. The conversation is
    /// always the implicit leading tab (id `"conversation"`) and can't be
    /// closed; file tabs append after it.
    struct FileTabState: Identifiable, Equatable {
        let tabId: String         // `${kind}:${targetId}:${path}` — stable
        let kind: APIClient.FsKind
        let targetId: String
        let path: String
        let server: String?
        let scope: String         // project_id (project) or ark agent_name
        var dirty: Bool

        var id: String { tabId }
    }
    @State private var openFileTabs: [FileTabState] = []
    /// Which file tab is currently shown in the top split pane. nil when
    /// no files are open (conversation takes the full pane).
    @State private var activeTabId: String? = nil
    /// Persisted height of the file pane above the splitter. Defaults to
    /// a comfortable starting size; users can drag the splitter to taste.
    @AppStorage("relay_file_pane_height") private var filePaneHeight: Double = 380

    init(authService: AuthService, themeManager: ThemeManager) {
        self.authService = authService
        self.themeManager = themeManager
        _relay = State(initialValue: RelayViewModel(authService: authService))
    }

    private var currentMessages: [Message] {
        relay.activeSessionId != nil ? relay.sessionMessages : relay.lobbyMessages
    }

    private var isRegular: Bool {
        horizontalSizeClass == .regular
    }

    var body: some View {
        Group {
            if isRegular {
                iPadLayout
            } else {
                iPhoneLayout
            }
        }
        .background(theme.surface)
        .fullScreenCover(isPresented: $showSettings) {
            AgentManagementView(
                agents: relay.agents,
                authService: authService,
                themeManager: themeManager,
                onChanged: { Task { await relay.refreshAgents() } }
            )
            .environment(\.relayTheme, themeManager.current)
            .environment(\.relayChatFontSize, themeManager.chatFontSize)
        }
        .onChange(of: showSettings) { _, isShowing in
            if !isShowing { Task { await relay.fetchPlatformSettings() } }
        }
        .fullScreenCover(isPresented: $showMenu) {
            menuSheet
        }
        .fullScreenCover(isPresented: $showActivityLog) {
            ActivityLogView()
                .environment(\.relayTheme, themeManager.current)
        }
        .sheet(isPresented: $showLabelEditor) {
            labelEditorSheet
        }
        .sheet(isPresented: $showProjectManager) {
            ProjectManagerView(relay: relay)
                .environment(\.relayTheme, themeManager.current)
        }
        .sheet(item: $createChatAgent) { agent in
            CreateChatSheet(
                relay: relay,
                agent: agent,
                onCreated: { sessionId in
                    Task {
                        // Pull the freshly-created session into the list,
                        // then enter it directly — no operator round-trip.
                        await relay.fetchSessions()
                        await relay.resumeSession(sessionId)
                    }
                },
            )
            .environment(\.relayTheme, themeManager.current)
        }
        .sheet(item: $endpointCheckAgent) { agent in
            EndpointCheckSheet(relay: relay, agent: agent)
                .environment(\.relayTheme, themeManager.current)
        }
        .sheet(
            // Look up the Session by id at present-time so the sheet's
            // Picker is initialised with the current binding. Dismissing
            // clears the id state, closing the sheet.
            item: Binding<Session?>(
                get: {
                    guard let sid = setProjectSessionId else { return nil }
                    return relay.sessions.first(where: { $0.sessionId == sid })
                },
                set: { newValue in
                    if newValue == nil { setProjectSessionId = nil }
                },
            ),
        ) { session in
            SetProjectSheet(relay: relay, session: session)
                .environment(\.relayTheme, themeManager.current)
        }
        .sheet(item: $attachmentEditorRequest) { req in
            // iPhone-only path — iPad routes through openFileTab into
            // the tabbed central pane. Full-screen navigation stack so
            // FileEditorView's toolbar (Save / Wrap / Find / Reload)
            // has somewhere to hang.
            NavigationStack {
                FileEditorView(
                    relay: relay,
                    kind: req.kind,
                    targetId: req.targetId,
                    path: req.path,
                    server: req.server,
                    scope: req.scope,
                    onDirtyChange: { _ in },
                )
                .navigationTitle(req.path.components(separatedBy: "/").last ?? req.path)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { attachmentEditorRequest = nil }
                    }
                }
            }
            .environment(\.relayTheme, themeManager.current)
        }
        // Sheet-based file browser — iPhone only. On regular size
        // class, the file browser renders inline as a column in
        // `iPadLayout` (see `iPadFileBrowserPanel`), so we gate the
        // sheet off entirely to avoid double-presenting.
        .sheet(isPresented: Binding(
            get: { showFileBrowser && !isRegular },
            set: { if !$0 { showFileBrowser = false } },
        )) {
            if let s = activeSession {
                // Phone layout keeps the inline preview/edit — no
                // central tab area to route into.
                FileBrowserView(
                    relay: relay,
                    session: s,
                    onOpenFile: nil,
                )
                .environment(\.relayTheme, themeManager.current)
            }
        }
        .alert("Rename Session", isPresented: $showRenameAlert) {
            TextField("Session name", text: $renameText)
            Button("Save") {
                if let sessionId = renameSessionId, !renameText.trimmingCharacters(in: .whitespaces).isEmpty {
                    Task { await relay.renameSession(sessionId, name: renameText.trimmingCharacters(in: .whitespaces)) }
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .modifier(CompactSessionAlerts(
            compactConfirmSessionId: $compactConfirmSessionId,
            compactError: $compactError,
            onConfirm: { sid in
                Task {
                    do { try await relay.compactSession(sid) }
                    catch { compactError = String(describing: error) }
                }
            },
        ))
        .modifier(DirtyCloseAlert(
            pendingCloseTabId: $pendingCloseTabId,
            tabPath: { tid in openFileTabs.first(where: { $0.tabId == tid })?.path },
            onDiscard: { tid in doCloseFileTab(tid) }
        ))
        .alert(
            "Unsaved edits",
            isPresented: Binding(
                get: { pendingSessionChangeDirtyPaths != nil },
                set: { if !$0 { pendingSessionChangeDirtyPaths = nil } },
            ),
            presenting: pendingSessionChangeDirtyPaths,
        ) { _ in
            Button("Discard", role: .destructive) {
                openFileTabs = []
                activeTabId = nil
                pendingSessionChangeDirtyPaths = nil
            }
            Button("Keep", role: .cancel) {
                // Keep the dirty tabs visible across the session
                // change so the user can navigate back to their
                // originating session and save them.
                pendingSessionChangeDirtyPaths = nil
            }
        } message: { paths in
            Text(
                "You have unsaved edits in:\n• "
                + paths.joined(separator: "\n• ")
                + "\n\nDiscard them?"
            )
        }
        .task { await relay.connect() }
        .onDisappear { Task { await relay.disconnect() } }
        .onChange(of: scenePhase) { _, phase in
            ActivityLog.shared.add("scene_phase", context: [
                "phase": String(describing: phase),
                "connected": relay.connected,
            ])
            if phase == .active {
                Task {
                    // Always resync on foreground — the app may have missed messages
                    // while backgrounded, especially if the agent finished in the background.
                    if !relay.connected {
                        await relay.reconnect()
                    } else {
                        // Connection appears alive but may be stale — resync session state
                        await relay.resync()
                    }
                }
            }
        }
        .onChange(of: relay.connected) { _, isConnected in
            if !isConnected && scenePhase == .active {
                Task { await relay.reconnect() }
            }
        }
        .modifier(SessionFilterRefetch(
            relay: relay,
            sidebarSearch: sidebarSearchQuery,
            sidebarLabel: sidebarLabelFilter,
            sidebarProject: sidebarProjectFilter,
            menuSearch: menuSearchQuery,
            menuLabel: menuLabelFilter,
            menuProject: menuProjectFilter,
        ))
        // Home-screen shortcut for a starred session. The view model holds
        // the request until the server confirms it, so this works before
        // the socket is up and while the app is still coming to the
        // foreground.
        .onChange(of: QuickActions.shared.pendingSessionId, initial: true) { _, _ in
            openPendingQuickAction()
        }
        .onReceive(NotificationCenter.default.publisher(for: .relayToggleMute)) { _ in
            relay.toggleMute()
        }
        .onReceive(NotificationCenter.default.publisher(for: .relayExitLive)) { _ in
            relay.exitLiveMode()
        }
        .onReceive(NotificationCenter.default.publisher(for: .relayEnterLive)) { _ in
            if !relay.connected {
                Task {
                    // Use reconnect (not connect) so any previously-active session
                    // is re-established on the server side — otherwise the next
                    // message would be routed to the lobby.
                    await relay.reconnect()
                    relay.enterLiveMode()
                }
            } else if !relay.isLiveMode {
                relay.enterLiveMode()
            }
        }
        .onKeyPress("/") {
            // Don't steal single-letter shortcuts while the user is typing
            // in any UIKit-backed text view — first-responder state isn't
            // visible to SwiftUI's FocusState, so we check view-model
            // flags the wrappers set instead.
            if relay.editorFocused { return .ignored }
            if isRegular && !relay.messageInputFocused && !sidebarSearchFocused {
                sidebarSearchFocused = true
                return .handled
            }
            return .ignored
        }
        .onKeyPress("m") {
            if relay.editorFocused { return .ignored }
            if !relay.messageInputFocused && !sidebarSearchFocused {
                relay.messageInputFocused = true
                return .handled
            }
            return .ignored
        }
        .onKeyPress(.escape) {
            // Editor focused → ask it to resign first responder.
            if relay.editorFocused {
                relay.resignEditorFocusTrigger &+= 1
                return .handled
            }
            if relay.messageInputFocused {
                relay.messageInputFocused = false
                return .handled
            }
            if sidebarSearchFocused { sidebarSearchFocused = false; return .handled }
            return .ignored
        }
    }

    // MARK: - iPhone Layout (unchanged)

    private var iPhoneLayout: some View {
        VStack(spacing: 0) {
            iPhoneHeader

            // Agent cards — only when in lobby
            if relay.connected && relay.activeSessionId == nil {
                AgentSelector(
                    agents: relay.agents,
                    activeAgentName: relay.activeAgentName,
                    onSelect: { agent in
                        Task { await selectAgent(agent) }
                    },
                    onCreateChat: { agent in createChatAgent = agent },
                    onEndpointCheck: { agent in endpointCheckAgent = agent }
                )
                .overlay(alignment: .bottom) {
                    Rectangle().fill(theme.border).frame(height: theme.borderWidth)
                }
            }

            sessionLabelsBar

            ConversationLog(
                messages: currentMessages,
                activeSessionId: relay.activeSessionId,
                activeAgentName: relay.activeAgentName,
                connected: relay.connected,
                diagnostics: diagnostics,
                onOpenAttachment: openAttachmentInEditor,
            )
            .frame(maxHeight: .infinity)

            if activeSessionIsArk {
                AgentActivityStrip(relay: relay)
            }
            CompactingChip(relay: relay)
            // Chat-origin uploads for the current session — hides when
            // empty. Rendered directly above InputBar so the user finds
            // status right where they initiated the upload.
            UploadStrip(
                uploads: relay.uploads.filter { $0.origin == .chat && $0.sessionId == relay.activeSessionId },
                onCancel: { relay.cancelUpload($0) },
                onDismiss: { relay.dismissUpload($0) },
            )
            InputBar(relay: relay, messageFocus: $relay.messageInputFocused)
        }
    }

    private var menuButtonIcon: some View {
        ThemedIcon(systemName: "line.3.horizontal")
            .font(theme.bodyFont(size: 22))
            .foregroundStyle(theme.textSecondary)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }

    /// Tap opens the session menu; long-press (when anything is starred)
    /// pops a quick switcher of every starred session.
    @ViewBuilder
    private var menuButton: some View {
        if relay.starredSessions.isEmpty {
            Button(action: { showMenu = true }) { menuButtonIcon }
        } else {
            Menu {
                Section("Starred") {
                    ForEach(relay.starredSessions) { session in
                        Button {
                            guard session.sessionId != relay.activeSessionId else { return }
                            Task { await relay.resumeSession(session.sessionId) }
                        } label: {
                            Label {
                                Text(session.name ?? session.agentName)
                                Text(session.agentName)
                            } icon: {
                                Image(systemName: session.sessionId == relay.activeSessionId
                                      ? "checkmark"
                                      : session.hasUnread ? "circle.fill" : "star")
                            }
                        }
                    }
                }
            } label: {
                menuButtonIcon
            } primaryAction: {
                showMenu = true
            }
            .accessibilityLabel("Menu")
            .accessibilityHint("Long-press for starred sessions")
        }
    }

    private var iPhoneHeader: some View {
        HStack(spacing: 12) {
            menuButton

            StatusOrb(
                activeSpeaker: relay.activeSpeaker,
                status: relay.status,
                connected: relay.connected,
                compact: true
            )

            Text(relay.activeAgentName ?? "Operator")
                .font(theme.headingFont(size: 20))
                .foregroundStyle(theme.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.6)

            Spacer()

            if relay.activeSessionId != nil {
                if fileBrowserAvailable {
                    Button(action: { showFileBrowser = true }) {
                        ThemedIcon(systemName: "folder")
                            .font(theme.bodyFont(size: 18, weight: .semibold))
                            .foregroundStyle(theme.textPrimary)
                            .frame(width: 44, height: 44)
                            .background(theme.elevated)
                            .clipShape(RoundedRectangle(cornerRadius: theme.cornerRadius))
                    }
                }
                sessionKebabMenu

                Button(action: { Task { await relay.leaveSession() } }) {
                    ThemedIcon(systemName: "xmark.circle.fill")
                        .font(theme.bodyFont(size: 18, weight: .semibold))
                        .foregroundStyle(theme.warning)
                        .frame(width: 44, height: 44)
                        .background(theme.warning.opacity(0.15))
                        .clipShape(RoundedRectangle(cornerRadius: theme.cornerRadius))
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(theme.surface.ignoresSafeArea(edges: .top))
        .overlay(alignment: .bottom) {
            Rectangle().fill(theme.border).frame(height: theme.borderWidth)
        }
    }

    // MARK: - iPad Layout

    private var iPadLayout: some View {
        HStack(spacing: 0) {
            iPadSidebar
                .frame(width: 280)

            Rectangle().fill(theme.border).frame(width: theme.borderWidth)

            iPadMainContent

            if showFileBrowser, let s = activeSession {
                Rectangle().fill(theme.border).frame(width: theme.borderWidth)

                iPadFileBrowserPanel(session: s)
                    .frame(width: 340)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.18), value: showFileBrowser)
    }

    /// File browser rendered as a leading column on iPad/Catalyst
    /// instead of a modal sheet. Mirrors the sheet contents but adds
    /// a header row with a close affordance so the panel can be
    /// dismissed without hunting for the folder button again.
    private func iPadFileBrowserPanel(session s: Session) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text("Files")
                    .font(theme.headingFont(size: 16, weight: .semibold))
                    .foregroundStyle(theme.textPrimary)
                Spacer()
                Button(action: { showFileBrowser = false }) {
                    ThemedIcon(systemName: "xmark")
                        .font(theme.bodyFont(size: 13, weight: .bold))
                        .foregroundStyle(theme.textSecondary)
                        .frame(width: 24, height: 24)
                        .background(theme.elevated)
                        .clipShape(RoundedRectangle(cornerRadius: theme.cornerRadius))
                }
                .help("Close files panel")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .overlay(alignment: .bottom) {
                Rectangle().fill(theme.border).frame(height: theme.borderWidth)
            }

            FileBrowserView(
                relay: relay,
                session: s,
                onOpenFile: { kind, targetId, path, server in
                    let scope: String = (kind == .project)
                        ? targetId
                        : (relay.agents.first(where: { $0.agentId == s.agentId })
                            .map { agent in
                                agent.llmModel.hasPrefix("ark:")
                                    ? String(agent.llmModel.dropFirst("ark:".count))
                                    : agent.llmModel
                            } ?? s.agentName)
                    openFileTab(
                        kind: kind, targetId: targetId, path: path,
                        server: server, scope: scope,
                    )
                },
            )
            .environment(\.relayTheme, themeManager.current)
        }
    }

    private var iPadSidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Sidebar header
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Relay")
                        .font(theme.headingFont(size: 20))
                        .foregroundStyle(theme.textPrimary)
                    Text(relay.activeAgentName.map { "Session with \($0)" } ?? "Lobby")
                        .font(theme.monoFont(size: 12))
                        .foregroundStyle(theme.textQuaternary)
                }

                Spacer()

                Button(action: { showProjectManager = true }) {
                    ThemedIcon(systemName: "folder")
                        .font(theme.bodyFont(size: 14, weight: .bold))
                        .foregroundStyle(theme.textPrimary)
                        .frame(width: 24, height: 24)
                        .background(theme.elevated)
                        .clipShape(RoundedRectangle(cornerRadius: theme.cornerRadius))
                }
                .help("Projects")

                Button(action: { showSettings = true }) {
                    ThemedIcon(systemName: "gearshape")
                        .font(theme.bodyFont(size: 14, weight: .bold))
                        .foregroundStyle(theme.textPrimary)
                        .frame(width: 24, height: 24)
                        .background(theme.elevated)
                        .clipShape(RoundedRectangle(cornerRadius: theme.cornerRadius))
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .overlay(alignment: .bottom) {
                Rectangle().fill(theme.border).frame(height: theme.borderWidth)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // Agents section
                    if relay.connected {
                        sidebarAgentsSection
                    }

                    if !relay.starredSessions.isEmpty {
                        sidebarStarredSection
                    }

                    // Session filters (Project + Label). Options come
                    // from the server-computed facets endpoint so
                    // values on older sessions past the 20-most-recent
                    // cap remain selectable. Row hides entirely when
                    // neither facet has values.
                    if !relay.sessionFacets.projectIds.isEmpty
                        || !relay.sessionFacets.labels.isEmpty
                    {
                        // Plain HStack rather than a horizontal
                        // ScrollView — SwiftUI's Menu popover gets
                        // clipped/reflowed for several seconds when
                        // its label lives inside a scrollable that
                        // isn't the root. Two compact chips fit the
                        // sidebar width comfortably; the value label
                        // caps at 120pt to keep them bounded.
                        HStack(spacing: 6) {
                            if !relay.sessionFacets.projectIds.isEmpty
                                || sidebarProjectFilter != nil
                            {
                                SessionFilterMenu(
                                    title: "Project",
                                    options: projectFilterOptions(active: sidebarProjectFilter),
                                    value: sidebarProjectFilter,
                                    onChange: { sidebarProjectFilter = $0 },
                                )
                            }
                            if !relay.sessionFacets.labels.isEmpty
                                || sidebarLabelFilter != nil
                            {
                                SessionFilterMenu(
                                    title: "Label",
                                    options: labelFilterOptions(active: sidebarLabelFilter),
                                    value: sidebarLabelFilter,
                                    onChange: { sidebarLabelFilter = $0 },
                                )
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 16)
                    }

                    // Sessions section. A search or filter re-fetches
                    // `relay.sessions`, so keep the section (and its
                    // search field) up while one is active even when it
                    // matches nothing.
                    if !relay.sessions.isEmpty || sidebarFiltering {
                        sidebarSessionsSection
                    }
                }
                .padding(.vertical, 12)
            }

            // Logout
            Button(action: { authService.logout() }) {
                ThemedLabel(title: "Logout", systemImage: "rectangle.portrait.and.arrow.right")
                    .font(theme.bodyFont(size: 13))
                    .foregroundStyle(theme.textQuaternary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .overlay(alignment: .top) {
                Rectangle().fill(theme.border).frame(height: theme.borderWidth)
            }
        }
        .background(theme.surface.opacity(0.5))
    }

    private var sidebarAgentsSection: some View {
        let visibleAgents = relay.agents
            .filter { !$0.isOperator }
            .sorted { ($0.sortOrder, $0.name) < ($1.sortOrder, $1.name) }

        return VStack(alignment: .leading, spacing: 6) {
            Text("AGENTS")
                .font(theme.labelFont(size: 12))
                .tracking(1.5)
                .foregroundStyle(theme.textQuaternary)
                .padding(.horizontal, 16)

            VStack(spacing: 2) {
                ForEach(visibleAgents) { agent in
                    let isActive = agent.name.lowercased() == (relay.activeAgentName ?? "").lowercased()
                    Button {
                        Task { await selectAgent(agent) }
                    } label: {
                        HStack(spacing: 8) {
                            StatusIndicator(
                                color: agent.status == .healthy ? theme.success
                                      : agent.status == .error ? theme.error
                                      : theme.primary
                            )

                            Text(agent.name)
                                .font(theme.bodyFont(size: 13, weight: .medium))
                                .foregroundStyle(isActive ? theme.successLight : theme.textSecondary)

                            Spacer()

                            Text(agent.llmProvider)
                                .font(theme.monoFont(size: 10))
                                .foregroundStyle(theme.textQuaternary)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(isActive ? theme.agentActive : Color.clear)
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        if agent.llmProvider == "ark" {
                            Button {
                                createChatAgent = agent
                            } label: {
                                Label("Create chat…", systemImage: "plus.bubble")
                            }
                        }
                        Button {
                            endpointCheckAgent = agent
                        } label: {
                            Label("Endpoint check", systemImage: "stethoscope")
                        }
                    }
                }
            }
        }
    }

    private var activeSession: Session? {
        relay.sessions.first(where: { $0.sessionId == relay.activeSessionId })
    }

    /// The Files affordance shows when the active session is ark-backed
    /// (workspace tab applicable) or bound to a project. Other providers
    /// have no filesystem to expose.
    private var fileBrowserAvailable: Bool {
        guard let s = activeSession else { return false }
        if s.projectId != nil { return true }
        return relay.agents.first(where: { $0.agentId == s.agentId })?.llmProvider == "ark"
    }

    /// True when the active session is backed by an ark agent — the
    /// only case where compaction is meaningful (other providers don't
    /// expose the endpoint).
    private var activeSessionIsArk: Bool {
        guard let s = activeSession else { return false }
        return relay.agents.first(where: { $0.agentId == s.agentId })?.llmProvider == "ark"
    }

    /// True while ark is compacting the active session — used to disable
    /// the menu item so the user can't kick off a second compaction
    /// while one is running.
    private var activeSessionIsCompacting: Bool {
        guard let sid = relay.activeSessionId else { return false }
        return relay.compacting[sid] != nil
    }

    /// Look up the project name for a session's `projectId` against the
    /// view-model's cached projects list. Returns nil if the session isn't
    /// bound or the project hasn't loaded yet.
    private func projectName(for session: Session) -> String? {
        guard let pid = session.projectId else { return nil }
        return relay.projects.first(where: { $0.id == pid })?.name
    }

    /// Options list for the project filter dropdown. Includes every
    /// project_id the facets endpoint returned, plus the currently-
    /// selected value if it's not in that set (so a stuck filter can
    /// always be cleared). Labels resolve to project names when known.
    private func projectFilterOptions(active: String?) -> [SessionFilterMenu.Option] {
        var ids = Set(relay.sessionFacets.projectIds)
        if let a = active { ids.insert(a) }
        return ids
            .map { pid in
                let name = relay.projects.first(where: { $0.id == pid })?.name ?? pid
                return SessionFilterMenu.Option(value: pid, label: name)
            }
            .sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
    }

    /// Options list for the label filter dropdown. Same semantics as
    /// the project version — server-supplied facets + currently-
    /// selected value.
    private func labelFilterOptions(active: String?) -> [SessionFilterMenu.Option] {
        var labels = Set(relay.sessionFacets.labels)
        if let a = active { labels.insert(a) }
        return labels
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            .map { SessionFilterMenu.Option(value: $0, label: $0) }
    }

    private var sidebarFiltering: Bool {
        !sidebarSearchQuery.isEmpty || sidebarLabelFilter != nil || sidebarProjectFilter != nil
    }

    private var menuFiltering: Bool {
        !menuSearchQuery.isEmpty || menuLabelFilter != nil || menuProjectFilter != nil
    }

    private var sidebarSessionsSection: some View {
        let filtered = relay.sessions.filter { session in
            if let filter = sidebarLabelFilter, !session.labels.contains(filter) { return false }
            if let pfilter = sidebarProjectFilter, session.projectId != pfilter { return false }
            // Search is the server's alone: it ranks by relevance and
            // matches message text the client never sees.
            return true
        }

        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("SESSIONS")
                    .font(theme.labelFont(size: 12))
                    .tracking(1.5)
                    .foregroundStyle(theme.textQuaternary)

                HStack(spacing: 4) {
                    TextField("/", text: $sidebarSessionSearch)
                        .font(theme.monoFont(size: 14))
                        .foregroundStyle(theme.textSecondary)
                        .textFieldStyle(.plain)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .background(theme.elevated)
                        .clipShape(RoundedRectangle(cornerRadius: theme.cornerRadius))
                        .focused($sidebarSearchFocused)
                        .onSubmit {
                            sidebarSearchQuery = sidebarSessionSearch
                        }
                    if !sidebarSessionSearch.isEmpty || !sidebarSearchQuery.isEmpty {
                        Button {
                            sidebarSessionSearch = ""
                            sidebarSearchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 14))
                                .foregroundStyle(theme.textQuaternary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                    .onKeyPress(.escape) {
                        sidebarSessionSearch = ""
                        sidebarSearchQuery = ""
                        sidebarSearchFocused = false
                        return .handled
                    }
                    .onKeyPress("/") {
                        if !sidebarSearchFocused {
                            sidebarSearchFocused = true
                            return .handled
                        }
                        return .ignored
                    }
            }
            .padding(.horizontal, 16)

            VStack(spacing: 2) {
                if filtered.isEmpty {
                    Text("No matching sessions")
                        .font(theme.bodyFont(size: 13))
                        .foregroundStyle(theme.textQuaternary)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                ForEach(filtered) { session in
                    sidebarSessionRow(session, showStar: true)
                }
                if relay.sessionsHasMore {
                    loadMoreSessionsButton(fontSize: 12)
                        .padding(.horizontal, 16)
                }
            }
        }
    }

    private func sidebarSessionRow(_ session: Session, showStar: Bool) -> some View {
        let isActive = relay.activeSessionId == session.sessionId
        return Button {
            Task { await relay.resumeSession(session.sessionId) }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    if session.status == "processing" {
                        BlinkingIndicator(color: theme.primary, size: 6)
                    } else if session.hasUnread {
                        StatusIndicator(color: theme.primary, size: 6)
                    }
                    Text(session.name ?? session.agentName)
                        .font(theme.bodyFont(size: 13, weight: .medium))
                        .foregroundStyle(isActive ? theme.successLight : theme.textSecondary)
                        .lineLimit(1)
                    if showStar && session.starred {
                        ThemedIcon(systemName: "star.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(theme.primary)
                    }
                }

                HStack(spacing: 4) {
                    Text(session.agentName)
                        .font(theme.monoFont(size: 11))
                        .foregroundStyle(theme.textQuaternary)
                    Text("·")
                        .foregroundStyle(theme.textQuaternary)
                    Text(session.status)
                        .font(theme.monoFont(size: 11))
                        .foregroundStyle(theme.textQuaternary)
                }

                if !session.labels.isEmpty || projectName(for: session) != nil {
                    HStack(spacing: 3) {
                        if let pn = projectName(for: session) {
                            Text(pn)
                                .font(theme.monoFont(size: 10, weight: .medium))
                                .foregroundStyle(theme.success)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(theme.success.opacity(0.18))
                                .clipShape(Capsule())
                        }
                        ForEach(session.labels.prefix(3), id: \.self) { label in
                            Text(label)
                                .font(theme.monoFont(size: 10, weight: .medium))
                                .foregroundStyle(theme.primary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(theme.primary.opacity(0.15))
                                .clipShape(Capsule())
                        }
                    }
                }

                if let match = session.match {
                    SessionMatchSnippet(match: match, agentName: session.agentName, fontSize: 11)
                } else if let summary = session.summary {
                    Text(summary)
                        .font(theme.bodyFont(size: 11))
                        .foregroundStyle(theme.textTertiary)
                        .lineLimit(2)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isActive ? theme.agentActive : Color.clear)
        }
        .buttonStyle(.plain)
        .contextMenu {
            starMenuButton(session.sessionId)

            Button {
                renameSessionId = session.sessionId
                renameText = session.name ?? ""
                showRenameAlert = true
            } label: {
                Label("Rename", systemImage: "pencil")
            }

            Button {
                // Prefer the ark server-side session id when
                // present — that's what `post_to_session` and
                // cron entries reference. Fall back to Relay's
                // own id for non-ark sessions.
                let id = session.providerState["ark"] ?? session.sessionId
                UIPasteboard.general.string = id
            } label: {
                Label("Copy Session ID", systemImage: "doc.on.doc")
            }

            if _sessionIsArk(session) {
                Button {
                    setProjectSessionId = session.sessionId
                } label: {
                    Label("Set Project…", systemImage: "folder")
                }
            }

            Button(role: .destructive) {
                Task { await relay.deleteSession(session.sessionId) }
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    /// iPad sidebar: every starred session in the user's order, above the
    /// recent list. Collapsible; drag a row onto another to reorder.
    private var sidebarStarredSection: some View {
        let unread = relay.starredSessions.contains { $0.hasUnread }
        return VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { sidebarStarredCollapsed.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Text("STARRED")
                        .font(theme.labelFont(size: 12))
                        .tracking(1.5)
                        .foregroundStyle(theme.textQuaternary)
                    Text("\(relay.starredSessions.count)")
                        .font(theme.monoFont(size: 11))
                        .foregroundStyle(theme.textQuaternary)
                    if sidebarStarredCollapsed && unread {
                        StatusIndicator(color: theme.primary, size: 6)
                    }
                    Spacer()
                    Image(systemName: sidebarStarredCollapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(theme.textQuaternary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 16)

            if !sidebarStarredCollapsed {
                VStack(spacing: 2) {
                    ForEach(relay.starredSessions) { session in
                        sidebarSessionRow(session, showStar: false)
                            .draggable(session.sessionId)
                            .dropDestination(for: String.self) { ids, _ in
                                guard let id = ids.first, id != session.sessionId else { return false }
                                relay.moveStarred(id, onto: session.sessionId)
                                return true
                            }
                    }
                }
            }
        }
    }

    private func loadMoreSessionsButton(fontSize: CGFloat) -> some View {
        Button {
            Task { await relay.loadMoreSessions() }
        } label: {
            Text("Load more")
                .font(theme.bodyFont(size: fontSize))
                .foregroundStyle(theme.textQuaternary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
        }
        .buttonStyle(.plain)
    }

    /// True when this session's agent is ark-backed. Sessions without a
    /// resolved agent (deleted mid-view, etc.) default to false so the
    /// UI never surfaces project ops on something ark can't handle.
    private func _sessionIsArk(_ session: Session) -> Bool {
        relay.agents.first(where: { $0.agentId == session.agentId })?.llmProvider == "ark"
    }

    private var iPadMainContent: some View {
        VStack(spacing: 0) {
            iPadHeader

            sessionLabelsBar

            // Top split — only visible when files are open. Conversation
            // lives below permanently so the user can chat while watching
            // a file.
            if relay.activeSessionId != nil && !openFileTabs.isEmpty {
                VStack(spacing: 0) {
                    iPadTabBar
                    if let tab = openFileTabs.first(where: { $0.tabId == activeTabId }) {
                        FileEditorView(
                            relay: relay,
                            kind: tab.kind,
                            targetId: tab.targetId,
                            path: tab.path,
                            server: tab.server,
                            scope: tab.scope,
                            onDirtyChange: { dirty in setTabDirty(tab.tabId, dirty: dirty) },
                        )
                        .id(tab.tabId)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        Spacer()
                    }
                }
                .frame(height: filePaneHeight)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(theme.border).frame(height: theme.borderWidth)
                }

                splitHandle
            }

            // Conversation pane — always at the bottom of the layout.
            VStack(spacing: 0) {
                ConversationLog(
                    messages: currentMessages,
                    activeSessionId: relay.activeSessionId,
                    activeAgentName: relay.activeAgentName,
                    connected: relay.connected,
                    diagnostics: diagnostics,
                    onOpenAttachment: openAttachmentInEditor,
                )
                .frame(maxHeight: .infinity)

                if activeSessionIsArk {
                AgentActivityStrip(relay: relay)
            }
            CompactingChip(relay: relay)
            // Chat-origin uploads for the current session — hides when
            // empty. Rendered directly above InputBar so the user finds
            // status right where they initiated the upload.
            UploadStrip(
                uploads: relay.uploads.filter { $0.origin == .chat && $0.sessionId == relay.activeSessionId },
                onCancel: { relay.cancelUpload($0) },
                onDismiss: { relay.dismissUpload($0) },
            )
            InputBar(relay: relay, messageFocus: $relay.messageInputFocused)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onChange(of: relay.activeSessionId) { _, _ in
            // Ephemeral tabs: leaving the session ditches every open
            // editor. If any have unsaved edits, surface an alert
            // first so the user doesn't lose work. Clean tabs close
            // silently as before.
            let dirty = openFileTabs.filter(\.dirty)
            if dirty.isEmpty {
                openFileTabs = []
                activeTabId = nil
            } else {
                pendingSessionChangeDirtyPaths = dirty.map(\.path)
                // Note: the session has ALREADY changed by the time
                // this fires. On cancel we keep the dirty tabs
                // visible so the user can navigate back to their
                // originating session and save them.
            }
        }
    }

    /// Drag handle between the file pane and the conversation. Drag down
    /// to grow the file pane, drag up to grow the conversation. Height is
    /// clamped and persisted to `@AppStorage` so it sticks across opens.
    /// Reads as a distinct band with a centered grip so users can see it's
    /// interactive — earlier revisions blended into the surface fill.
    @ViewBuilder
    private var splitHandle: some View {
        ZStack {
            theme.elevated
            // Centered grip — a short pill that telegraphs draggability.
            Capsule()
                .fill(theme.textQuaternary)
                .frame(width: 36, height: 3)
        }
        .frame(height: 12)
        .overlay(alignment: .top) {
            Rectangle().fill(theme.border).frame(height: theme.borderWidth)
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(theme.border).frame(height: theme.borderWidth)
        }
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let next = filePaneHeight + value.translation.height
                    filePaneHeight = max(120, min(900, next))
                }
                .onEnded { _ in
                    filePaneHeight = max(120, min(900, filePaneHeight))
                }
        )
    }

    @ViewBuilder
    private var iPadTabBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 0) {
                ForEach(openFileTabs) { tab in
                    let filename = tab.path.split(separator: "/").last.map(String.init) ?? tab.path
                    tabButton(
                        label: filename,
                        active: activeTabId == tab.tabId,
                        dirty: tab.dirty,
                        onTap: { activeTabId = tab.tabId },
                        onClose: { closeFileTab(tab.tabId) },
                    )
                }
            }
        }
        .frame(height: 34)
        .background(theme.surface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(theme.border).frame(height: theme.borderWidth)
        }
    }

    private func tabButton(
        label: String, active: Bool, dirty: Bool,
        onTap: @escaping () -> Void, onClose: (() -> Void)?,
    ) -> some View {
        HStack(spacing: 4) {
            if dirty {
                Circle().fill(theme.warning).frame(width: 6, height: 6)
            }
            Button(action: onTap) {
                Text(label)
                    .font(theme.bodyFont(size: 13, weight: active ? .medium : .regular))
                    .foregroundStyle(active ? theme.textPrimary : theme.textQuaternary)
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
            if let close = onClose {
                Button(action: close) {
                    // Keep the icon small but expand the tappable
                    // rectangle around it. `contentShape` makes the
                    // whole 28×28 hit region live regardless of
                    // where the icon glyph actually paints — Apple's
                    // HIG minimum is 44 but tabs are visually
                    // dense, so 28 is a reasonable middle ground
                    // that stays comfortably tappable on iPad
                    // without pushing labels around.
                    Image(systemName: "xmark")
                        .font(.system(size: 11))
                        .foregroundStyle(theme.textQuaternary)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(active ? theme.elevated : Color.clear)
        .overlay(alignment: .trailing) {
            Rectangle().fill(theme.border).frame(width: theme.borderWidth)
        }
    }

    // MARK: - Tab actions

    /// User tapped an agent to switch into a new session. If we're
    /// already in one, leave it FIRST so the "connect me to …"
    /// message routes through the lobby operator instead of getting
    /// delivered to the current session's agent as a literal
    /// message. The backend WS handler processes `leave_session`
    /// before `text_input`, so by the time the connect request is
    /// parsed, active_session_id is null and the lobby fast-path
    /// picks it up.
    private func openPendingQuickAction() {
        guard let id = QuickActions.shared.pendingSessionId else { return }
        QuickActions.shared.pendingSessionId = nil
        showMenu = false
        Task { await relay.openRequestedSession(id) }
    }

    private func selectAgent(_ agent: Agent) async {
        if relay.activeSessionId != nil {
            await relay.leaveSession()
        }
        await relay.sendMessage("connect me to \(agent.name)")
    }

    /// Resolve an agent-shared FileAttachment's workspace/project ref
    /// to the values `openFileTab` needs, then either route into the
    /// iPad tab bar or (on iPhone) trigger a full-screen editor sheet.
    /// Bails out silently if the attachment lacks a ref or its ark
    /// scope doesn't match any known agent.
    private func openAttachmentInEditor(_ att: FileAttachment) {
        guard let scope = att.scope, let path = att.path else { return }
        let kind: APIClient.FsKind
        let targetId: String
        let server: String?
        switch att.kind {
        case "project":
            // Project files are addressed by project_id (the scope).
            kind = .project
            targetId = scope
            server = att.server
        case "workspace":
            // Workspace files are addressed by Relay agent_id; scope is
            // the ark agent name.
            guard let agent = relay.agents.first(where: { a in
                let name = a.llmModel.hasPrefix("ark:")
                    ? String(a.llmModel.dropFirst("ark:".count))
                    : a.llmModel
                return name == scope
            }) else { return }
            kind = .workspace
            targetId = agent.agentId
            server = agent.llmBaseUrl
        default:
            return
        }
        if horizontalSizeClass == .regular {
            openFileTab(kind: kind, targetId: targetId, path: path, server: server, scope: scope)
        } else {
            attachmentEditorRequest = AttachmentEditorRequest(
                kind: kind, targetId: targetId, path: path, server: server, scope: scope,
            )
        }
    }

    private func openFileTab(
        kind: APIClient.FsKind, targetId: String, path: String,
        server: String?, scope: String,
    ) {
        let tabId = "\(kind.rawValue):\(targetId):\(path)"
        if openFileTabs.first(where: { $0.tabId == tabId }) == nil {
            openFileTabs.append(
                FileTabState(
                    tabId: tabId, kind: kind, targetId: targetId,
                    path: path, server: server, scope: scope, dirty: false,
                ),
            )
        }
        activeTabId = tabId
    }

    private func closeFileTab(_ tabId: String) {
        // If the tab has unsaved edits, route through the confirm alert
        // so the user can explicitly discard or back out. Clean tabs
        // close immediately.
        if let tab = openFileTabs.first(where: { $0.tabId == tabId }), tab.dirty {
            pendingCloseTabId = tabId
            return
        }
        doCloseFileTab(tabId)
    }

    /// Actually drops the tab from state — invoked either directly (clean
    /// tab) or after the user confirms the discard.
    private func doCloseFileTab(_ tabId: String) {
        let wasActive = activeTabId == tabId
        openFileTabs.removeAll(where: { $0.tabId == tabId })
        if wasActive {
            // Fall back to the last remaining tab, or nil if we just
            // closed the only open file — the split pane collapses.
            activeTabId = openFileTabs.last?.tabId
        }
    }

    private func setTabDirty(_ tabId: String, dirty: Bool) {
        guard let idx = openFileTabs.firstIndex(where: { $0.tabId == tabId }) else { return }
        if openFileTabs[idx].dirty != dirty {
            openFileTabs[idx].dirty = dirty
        }
    }

    private var iPadHeader: some View {
        HStack(spacing: 12) {
            StatusOrb(
                activeSpeaker: relay.activeSpeaker,
                status: relay.status,
                connected: relay.connected,
                compact: true
            )

            Text(relay.activeAgentName ?? "Operator")
                .font(theme.headingFont(size: 20))
                .foregroundStyle(theme.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.6)

            Spacer()

            if relay.activeSessionId != nil {
                if fileBrowserAvailable {
                    Button(action: { showFileBrowser = true }) {
                        ThemedIcon(systemName: "folder")
                            .font(theme.bodyFont(size: 18, weight: .semibold))
                            .foregroundStyle(theme.textPrimary)
                            .frame(width: 44, height: 44)
                            .background(theme.elevated)
                            .clipShape(RoundedRectangle(cornerRadius: theme.cornerRadius))
                    }
                }
                sessionKebabMenu

                Button(action: { Task { await relay.leaveSession() } }) {
                    ThemedIcon(systemName: "xmark.circle.fill")
                        .font(theme.bodyFont(size: 18, weight: .semibold))
                        .foregroundStyle(theme.warning)
                        .frame(width: 44, height: 44)
                        .background(theme.warning.opacity(0.15))
                        .clipShape(RoundedRectangle(cornerRadius: theme.cornerRadius))
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(theme.surface.ignoresSafeArea(edges: .top))
        .overlay(alignment: .bottom) {
            Rectangle().fill(theme.border).frame(height: theme.borderWidth)
        }
    }

    // MARK: - Shared Components

    private var sessionKebabMenu: some View {
        Menu {
            if let sid = relay.activeSessionId {
                starMenuButton(sid)
            }

            Button {
                renameSessionId = relay.activeSessionId
                renameText = relay.sessions.first(where: { $0.sessionId == relay.activeSessionId })?.name ?? ""
                showRenameAlert = true
            } label: {
                Label("Rename Session", systemImage: "pencil")
            }

            Button {
                showLabelEditor = true
            } label: {
                Label("Manage Labels", systemImage: "tag")
            }

            Button {
                diagnostics.toggle()
            } label: {
                // Checkmark image on the Label conveys the toggle state inside
                // a Menu without needing a separate Toggle widget.
                Label(
                    "Diagnostics",
                    systemImage: diagnostics ? "checkmark.circle.fill" : "info.circle"
                )
            }

            if activeSessionIsArk {
                Button {
                    compactError = nil
                    compactConfirmSessionId = relay.activeSessionId
                } label: {
                    Label("Compact Session", systemImage: "text.append")
                }
                .disabled(activeSessionIsCompacting)
            }
        } label: {
            ThemedIcon(systemName: "ellipsis")
                .font(theme.bodyFont(size: 24, weight: .bold))
                .foregroundStyle(theme.textPrimary)
                .frame(width: 48, height: 48)
                .background(theme.elevated)
                .clipShape(RoundedRectangle(cornerRadius: theme.cornerRadius))
        }
    }

    @ViewBuilder
    private var sessionLabelsBar: some View {
        if relay.activeSessionId != nil {
            let sessionName = relay.sessions.first(where: { $0.sessionId == relay.activeSessionId })?.name

            VStack(alignment: .leading, spacing: 4) {
                Text(sessionName ?? "<New session>")
                    .font(theme.monoFont(size: 18))
                    .foregroundStyle(theme.textTertiary)
                    .lineLimit(1)
                    .padding(.horizontal, 16)

                if !relay.activeSessionLabels.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(relay.activeSessionLabels, id: \.self) { label in
                                Text(label)
                                    .font(theme.bodyFont(size: 20, weight: .medium))
                                    .foregroundStyle(theme.primary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(theme.primary.opacity(0.15))
                                    .clipShape(Capsule())
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                }
            }
            .padding(.vertical, 6)
            .overlay(alignment: .bottom) {
                Rectangle().fill(theme.border).frame(height: theme.borderWidth)
            }
        }
    }

    // MARK: - Menu Sheet (iPhone only)

    private enum MenuTab: String, CaseIterable, Identifiable {
        case starred, all
        var id: String { rawValue }
        var title: String { self == .starred ? "Starred" : "All" }
        var icon: String { self == .starred ? "star.fill" : "clock" }
    }

    private var menuTab: MenuTab { MenuTab(rawValue: menuTabRaw) ?? .starred }

    /// Close the menu, then run `action` once the cover has gone (a sheet
    /// presented while the cover is still up would be hidden behind it).
    private func openFromMenu(_ action: @escaping () -> Void) {
        showMenu = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: action)
    }

    /// Starred sessions narrowed by a text filter (name, summary, agent,
    /// labels) and optional label/project filters. Local: the whole
    /// starred list is already loaded.
    private func filteredStarred(search: String, label: String?, project: String?) -> [Session] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        return relay.starredSessions.filter { s in
            if let label, !s.labels.contains(label) { return false }
            if let project, s.projectId != project { return false }
            guard !q.isEmpty else { return true }
            let fields = [s.name ?? "", s.summary ?? "", s.agentName] + s.labels
            return fields.contains { $0.lowercased().contains(q) }
        }
    }

    private func starMenuButton(_ sessionId: String) -> some View {
        let starred = relay.isStarred(sessionId)
        return Button {
            relay.toggleStarred(sessionId)
        } label: {
            Label(starred ? "Unstar" : "Star", systemImage: starred ? "star.slash" : "star")
        }
    }

    private var menuTabBar: some View {
        HStack(spacing: 0) {
            ForEach(MenuTab.allCases) { tab in
                let selected = menuTab == tab
                Button {
                    menuTabRaw = tab.rawValue
                    starredEditMode = .inactive
                } label: {
                    VStack(spacing: 8) {
                        HStack(spacing: 6) {
                            ThemedIcon(systemName: tab.icon)
                                .font(.system(size: 14))
                            Text(tab.title.uppercased())
                                .font(theme.labelFont(size: 13))
                                .tracking(1)
                            if tab == .starred && !relay.starredSessions.isEmpty {
                                Text("\(relay.starredSessions.count)")
                                    .font(theme.monoFont(size: 12))
                                    .foregroundStyle(theme.textQuaternary)
                            }
                        }
                        .foregroundStyle(selected ? theme.primary : theme.textTertiary)
                        Rectangle()
                            .fill(selected ? theme.primary : Color.clear)
                            .frame(height: 2)
                    }
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .overlay(alignment: .bottom) {
            Rectangle().fill(theme.border).frame(height: theme.borderWidth)
        }
    }

    private var menuSheet: some View {
        NavigationStack {
            VStack(spacing: 0) {
                menuTabBar
                List {
                    menuFilterSection
                    switch menuTab {
                    case .starred: menuStarredSection
                    case .all: menuAllSection
                    }
                }
                .environment(\.editMode, $starredEditMode)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Button { openFromMenu { showSettings = true } } label: {
                            Label("Settings", systemImage: "gearshape")
                        }
                        Button { openFromMenu { showProjectManager = true } } label: {
                            Label("Projects", systemImage: "folder")
                        }
                        Button { openFromMenu { showActivityLog = true } } label: {
                            Label("Activity Log", systemImage: "list.bullet.rectangle")
                        }
                        Divider()
                        Button(role: .destructive) {
                            showMenu = false
                            authService.logout()
                        } label: {
                            Label("Logout", systemImage: "rectangle.portrait.and.arrow.right")
                        }
                    } label: {
                        ThemedIcon(systemName: "gearshape")
                            .font(theme.bodyFont(size: 18))
                            .foregroundStyle(theme.textSecondary)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Settings and account")
                }
                ToolbarItem(placement: .principal) {
                    Text("Sessions")
                        .font(theme.headingFont(size: 18))
                        .foregroundStyle(theme.textPrimary)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showMenu = false } label: {
                        Text("Done")
                            .font(theme.bodyFont(size: 16, weight: .medium))
                            .foregroundStyle(theme.primary)
                    }
                }
            }
        }
        .background(theme.surface)
        .onAppear {
            // Opens on the last tab used, but never on an empty Starred.
            if relay.starredSessions.isEmpty { menuTabRaw = MenuTab.all.rawValue }
            starredEditMode = .inactive
        }
    }

    /// Project + Label filters (same dropdowns as the iPad sidebar),
    /// shared by both tabs. Hidden when neither facet has values.
    @ViewBuilder
    private var menuFilterSection: some View {
        if !relay.sessionFacets.projectIds.isEmpty
            || !relay.sessionFacets.labels.isEmpty
        {
            Section(header: Text("Filter").font(theme.labelFont(size: 12)).tracking(1).foregroundStyle(theme.primary)) {
                // Plain HStack — same rationale as the iPad sidebar. Menu
                // popovers clip weirdly when nested inside a non-root
                // scrollable.
                HStack(spacing: 6) {
                    if !relay.sessionFacets.projectIds.isEmpty
                        || menuProjectFilter != nil
                    {
                        SessionFilterMenu(
                            title: "Project",
                            options: projectFilterOptions(active: menuProjectFilter),
                            value: menuProjectFilter,
                            onChange: { menuProjectFilter = $0 },
                        )
                    }
                    if !relay.sessionFacets.labels.isEmpty
                        || menuLabelFilter != nil
                    {
                        SessionFilterMenu(
                            title: "Label",
                            options: labelFilterOptions(active: menuLabelFilter),
                            value: menuLabelFilter,
                            onChange: { menuLabelFilter = $0 },
                        )
                    }
                    Spacer(minLength: 0)
                }
                .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                .listRowBackground(Color.clear)
            }
        }
    }

    private func menuSearchField(placeholder: String) -> some View {
        HStack(spacing: 4) {
            TextField(placeholder, text: $menuSessionSearch)
                .font(theme.bodyFont(size: 16))
                .foregroundStyle(theme.textSecondary)
                .textFieldStyle(.plain)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(theme.elevated)
                .clipShape(RoundedRectangle(cornerRadius: theme.cornerRadius))
                .onSubmit {
                    menuSearchQuery = menuSessionSearch
                }
            if !menuSessionSearch.isEmpty || !menuSearchQuery.isEmpty {
                Button {
                    menuSessionSearch = ""
                    menuSearchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(theme.textQuaternary)
                }
                .buttonStyle(.plain)
            }
        }
    }

    /// Starred tab: every starred session in the user's order, filtered
    /// as you type. "Reorder" switches the list into drag mode — only
    /// when unfiltered, since a move inside a filtered list is ambiguous.
    @ViewBuilder
    private var menuStarredSection: some View {
        let shown = filteredStarred(
            search: menuSessionSearch, label: menuLabelFilter, project: menuProjectFilter,
        )
        let filtering = shown.count != relay.starredSessions.count
            || !menuSessionSearch.trimmingCharacters(in: .whitespaces).isEmpty
        Section(header:
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Starred")
                        .font(theme.labelFont(size: 12))
                        .tracking(1)
                        .foregroundStyle(theme.primary)
                    Spacer()
                    if relay.starredSessions.count > 1 && !filtering {
                        Button {
                            withAnimation {
                                starredEditMode = starredEditMode.isEditing ? .inactive : .active
                            }
                        } label: {
                            Text(starredEditMode.isEditing ? "Done" : "Reorder")
                                .font(theme.bodyFont(size: 14, weight: .medium))
                                .foregroundStyle(theme.primary)
                                .textCase(nil)
                        }
                        .buttonStyle(.plain)
                    }
                }
                if !relay.starredSessions.isEmpty {
                    menuSearchField(placeholder: "Filter starred...")
                }
            }
        ) {
            if relay.starredSessions.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("No starred sessions yet")
                        .font(theme.bodyFont(size: 15, weight: .medium))
                        .foregroundStyle(theme.textSecondary)
                    Text("In All, swipe right on a session or long-press it to star it. Long-press the menu button to jump to a starred session; the first four also appear when you long-press the app icon.")
                        .font(theme.bodyFont(size: 14))
                        .foregroundStyle(theme.textTertiary)
                }
                .padding(.vertical, 4)
            } else if shown.isEmpty {
                Text("No matching starred sessions")
                    .font(theme.bodyFont(size: 14))
                    .foregroundStyle(theme.textQuaternary)
            }
            ForEach(shown) { session in
                menuSessionRow(session, showStar: false)
            }
            .onMove(perform: filtering ? nil : { from, to in
                relay.moveStarred(fromOffsets: from, toOffset: to)
            })
        }
    }

    /// All tab: every session, newest first, paged; a search (on return)
    /// is ranked by the server across message text.
    @ViewBuilder
    private var menuAllSection: some View {
        let filteredSessions = relay.sessions.filter { session in
            if let filter = menuLabelFilter, !session.labels.contains(filter) { return false }
            if let pfilter = menuProjectFilter, session.projectId != pfilter { return false }
            return true
        }
        Section(header:
            VStack(alignment: .leading, spacing: 6) {
                Text("All sessions")
                    .font(theme.labelFont(size: 12))
                    .tracking(1)
                    .foregroundStyle(theme.primary)
                menuSearchField(placeholder: "Search sessions...")
            }
        ) {
            // A List hides an empty section's header, which holds the
            // search field — always give it a row.
            if filteredSessions.isEmpty {
                Text(relay.sessions.isEmpty && !menuFiltering ? "No sessions yet" : "No matching sessions")
                    .font(theme.bodyFont(size: 14))
                    .foregroundStyle(theme.textQuaternary)
            }
            ForEach(filteredSessions) { session in
                menuSessionRow(session, showStar: true)
            }
            if relay.sessionsHasMore {
                loadMoreSessionsButton(fontSize: 15)
            }
        }
    }

    private func menuSessionRow(_ session: Session, showStar: Bool) -> some View {
        Button(action: {
            showMenu = false
            Task { await relay.resumeSession(session.sessionId) }
        }) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    if session.status == "processing" {
                        BlinkingIndicator(color: theme.primary, size: 6)
                    } else if session.hasUnread {
                        StatusIndicator(color: theme.primary, size: 6)
                    }
                    Text(session.name ?? session.agentName)
                        .font(theme.bodyFont(size: 16, weight: .medium))
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(1)
                    if showStar && session.starred {
                        ThemedIcon(systemName: "star.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(theme.primary)
                    }
                }

                HStack(spacing: 4) {
                    Text(session.agentName)
                        .font(theme.monoFont(size: 14))
                        .foregroundStyle(theme.textQuaternary)

                    Text("·")
                        .foregroundStyle(theme.textQuaternary)

                    Text(session.status)
                        .font(theme.monoFont(size: 14))
                        .foregroundStyle(theme.textQuaternary)
                }

                if !session.labels.isEmpty || projectName(for: session) != nil {
                    HStack(spacing: 4) {
                        if let pn = projectName(for: session) {
                            Text(pn)
                                .font(theme.monoFont(size: 18, weight: .medium))
                                .foregroundStyle(theme.success)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(theme.success.opacity(0.18))
                                .clipShape(Capsule())
                        }
                        ForEach(session.labels, id: \.self) { label in
                            Text(label)
                                .font(theme.monoFont(size: 18, weight: .medium))
                                .foregroundStyle(theme.primary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(theme.primary.opacity(0.15))
                                .clipShape(Capsule())
                        }
                    }
                }

                if let match = session.match {
                    SessionMatchSnippet(match: match, agentName: session.agentName, fontSize: 14)
                } else if let summary = session.summary {
                    Text(summary)
                        .font(theme.bodyFont(size: 14))
                        .foregroundStyle(theme.textTertiary)
                        .lineLimit(2)
                }
            }
            .padding(.vertical, 2)
        }
        .buttonStyle(.plain)
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            let starred = relay.isStarred(session.sessionId)
            Button {
                relay.toggleStarred(session.sessionId)
            } label: {
                Label(starred ? "Unstar" : "Star", systemImage: starred ? "star.slash" : "star.fill")
            }
            .tint(.yellow)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                Task { await relay.deleteSession(session.sessionId) }
            } label: {
                Label("Delete", systemImage: "trash")
            }

            Button {
                renameSessionId = session.sessionId
                renameText = session.name ?? ""
                showMenu = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    showRenameAlert = true
                }
            } label: {
                Label("Rename", systemImage: "pencil")
            }
            .tint(.blue)
        }
        .contextMenu {
            starMenuButton(session.sessionId)
            Button {
                let id = session.providerState["ark"] ?? session.sessionId
                UIPasteboard.general.string = id
            } label: {
                Label("Copy Session ID", systemImage: "doc.on.doc")
            }
            if _sessionIsArk(session) {
                Button {
                    setProjectSessionId = session.sessionId
                    // Dismiss the sheet so the dialog
                    // presented from the main view isn't
                    // hidden behind it.
                    showMenu = false
                } label: {
                    Label("Set Project…", systemImage: "folder")
                }
            }
        }
    }

    // MARK: - Label Editor Sheet

    private var labelEditorSheet: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                if relay.activeSessionLabels.isEmpty {
                    Text("No labels yet")
                        .font(theme.bodyFont(size: 14))
                        .foregroundStyle(theme.textTertiary)
                        .padding(.horizontal, 16)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(relay.activeSessionLabels, id: \.self) { label in
                                HStack(spacing: 4) {
                                    Text(label)
                                        .font(theme.bodyFont(size: 20, weight: .medium))
                                        .foregroundStyle(theme.primary)

                                    Button {
                                        guard let sessionId = relay.activeSessionId else { return }
                                        let newLabels = relay.activeSessionLabels.filter { $0 != label }
                                        Task { await relay.updateSessionLabels(sessionId, labels: newLabels) }
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .font(theme.bodyFont(size: 18))
                                            .foregroundStyle(theme.primary.opacity(0.6))
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(theme.primary.opacity(0.15))
                                .clipShape(Capsule())
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                }

                HStack(spacing: 8) {
                    TextField("Add a label...", text: $labelInputText)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit {
                            addLabel()
                        }

                    Button("Add") {
                        addLabel()
                    }
                    .disabled(labelInputText.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .padding(.horizontal, 16)

                // Existing labels as quick-add suggestions. Sourced from
                // `relay.allLabels` (server-side authoritative list) — using
                // `relay.sessions.flatMap(\.labels)` would only surface
                // labels that happen to be on a session in the recent slice
                // currently in memory, hiding labels on older sessions.
                let existingLabels = relay.allLabels
                    .filter { !relay.activeSessionLabels.contains($0) }
                if !existingLabels.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Existing Labels")
                            .font(theme.labelFont(size: 14))
                            .foregroundStyle(theme.textQuaternary)
                            .padding(.horizontal, 16)

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(existingLabels, id: \.self) { label in
                                    Button {
                                        guard let sessionId = relay.activeSessionId else { return }
                                        let newLabels = relay.activeSessionLabels + [label]
                                        Task { await relay.updateSessionLabels(sessionId, labels: newLabels) }
                                    } label: {
                                        HStack(spacing: 4) {
                                            Image(systemName: "plus.circle.fill")
                                                .font(theme.bodyFont(size: 18))
                                            Text(label)
                                                .font(theme.bodyFont(size: 20, weight: .medium))
                                        }
                                        .foregroundStyle(theme.textTertiary)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(theme.elevated)
                                        .clipShape(Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 16)
                        }
                    }
                }

                Spacer()
            }
            .padding(.top, 16)
            .navigationTitle("Manage Labels")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { showLabelEditor = false }
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func addLabel() {
        let trimmed = labelInputText.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, let sessionId = relay.activeSessionId else { return }
        let newLabels = relay.activeSessionLabels + [trimmed]
        Task { await relay.updateSessionLabels(sessionId, labels: newLabels) }
        labelInputText = ""
    }
}

/// Confirm + error alerts for the "Compact session" action. Extracted
/// into a `ViewModifier` for the same reason as `DirtyCloseAlert` —
/// chaining two more `.alert(...)` calls onto RelayView's body tips
/// the SwiftUI type-checker over.
/// Consolidates the six `.onChange(of:)` handlers that used to be
/// attached inline in `RelayView.body` — three for the iPad sidebar
/// filters (search / label / project) and three for the iPhone menu.
/// Broken out for the same reason as `DirtyCloseAlert`: chaining that
/// many closures into an already-large `body` tips the Swift
/// type-checker over its budget.
private struct SessionFilterRefetch: ViewModifier {
    let relay: RelayViewModel
    let sidebarSearch: String
    let sidebarLabel: String?
    let sidebarProject: String?
    let menuSearch: String
    let menuLabel: String?
    let menuProject: String?

    func body(content: Content) -> some View {
        content
            .onChange(of: sidebarSearch) { _, _ in refetchSidebar() }
            .onChange(of: sidebarLabel) { _, _ in refetchSidebar() }
            .onChange(of: sidebarProject) { _, _ in refetchSidebar() }
            .onChange(of: menuSearch) { _, _ in refetchMenu() }
            .onChange(of: menuLabel) { _, _ in refetchMenu() }
            .onChange(of: menuProject) { _, _ in refetchMenu() }
    }

    private func refetchSidebar() {
        let s = sidebarSearch, l = sidebarLabel, p = sidebarProject
        Task { await relay.fetchSessions(search: s, label: l, project: p) }
    }

    private func refetchMenu() {
        let s = menuSearch, l = menuLabel, p = menuProject
        Task { await relay.fetchSessions(search: s, label: l, project: p) }
    }
}

private struct CompactSessionAlerts: ViewModifier {
    @Binding var compactConfirmSessionId: String?
    @Binding var compactError: String?
    let onConfirm: (String) -> Void

    func body(content: Content) -> some View {
        content
            .alert(
                "Compact this session?",
                isPresented: Binding(
                    get: { compactConfirmSessionId != nil },
                    set: { if !$0 { compactConfirmSessionId = nil } },
                ),
            ) {
                Button("Compact") {
                    // Dismiss right away — the visible UI update (chip,
                    // then divider) arrives via the WS event stream, and
                    // any POST error is surfaced by the sibling alert.
                    if let sid = compactConfirmSessionId {
                        compactConfirmSessionId = nil
                        onConfirm(sid)
                    }
                }
                Button("Cancel", role: .cancel) { compactConfirmSessionId = nil }
            } message: {
                Text("The agent will summarize the conversation so far. Older turns stay visible, but the agent will only see the summary from the next message on.")
            }
            .alert(
                "Compaction failed",
                isPresented: Binding(
                    get: { compactError != nil },
                    set: { if !$0 { compactError = nil } },
                ),
            ) {
                Button("OK", role: .cancel) { compactError = nil }
            } message: {
                Text(compactError ?? "")
            }
    }
}

/// Pulled out as a `ViewModifier` because inlining its `.alert(...)` chain
/// into `RelayView`'s already-large `body` blew past Swift's type-check
/// budget. Same behavior either way.
private struct DirtyCloseAlert: ViewModifier {
    @Binding var pendingCloseTabId: String?
    let tabPath: (String) -> String?
    let onDiscard: (String) -> Void

    func body(content: Content) -> some View {
        content.alert(
            "Discard unsaved changes?",
            isPresented: Binding(
                get: { pendingCloseTabId != nil },
                set: { if !$0 { pendingCloseTabId = nil } }
            ),
            presenting: pendingCloseTabId,
        ) { tid in
            Button("Discard", role: .destructive) {
                onDiscard(tid)
                pendingCloseTabId = nil
            }
            Button("Cancel", role: .cancel) { pendingCloseTabId = nil }
        } message: { tid in
            if let p = tabPath(tid) {
                Text("\(p) has unsaved changes.")
            } else {
                Text("Unsaved changes will be lost.")
            }
        }
    }
}
