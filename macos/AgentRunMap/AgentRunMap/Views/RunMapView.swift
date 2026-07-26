import AppKit
import SwiftUI

struct FailedToolFocus: Equatable {
    let nodeID: String
    let entryID: String?
    let requestID: UUID
}

struct RunMapView: View {
    private enum Presentation: String, CaseIterable, Identifiable {
        case metro = "Metro"
        case outline = "Outline"
        case disk = "Diff"

        var id: String { rawValue }
    }

    private enum SessionScope: String, CaseIterable, Identifiable {
        case main = "Main"
        case all = "All"
        case subagents = "Sub-agents"

        var id: String { rawValue }
    }

    private struct SessionDateSection: Identifiable {
        let id: String
        let title: String
        var sessions: [SessionSummary]
    }

    @EnvironmentObject private var appModel: AppModel
    @State private var selectedNodeId: String?
    @State private var failedToolFocus: FailedToolFocus?
    /// Stack of prior detail selections when drilling into tool groups / children.
    @State private var detailHistory: [String] = []
    @State private var presentation: Presentation = .metro
    @State private var sessionSearch = ""
    @State private var sessionScope: SessionScope = .main
    @State private var selectedProject = ""
    /// Consent is scoped to one session and one app run; it is never persisted globally.
    @State private var aiTitlesConfirmedSessionId: String?
    @State private var showAITitlesPrivacyConfirmation = false

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                sessionBrowserControls
                Divider()

                List(selection: bindingSelection) {
                    ForEach(sessionDateSections) { section in
                        Section(section.title) {
                            ForEach(section.sessions) { session in
                                SessionRowView(
                                    session: session,
                                    displayTitle: appModel.listLabel(for: session),
                                    isLive: appModel.isSessionLive(session)
                                )
                                .tag(session.path)
                                .contextMenu {
                                    Button("Resume in Terminal") {
                                        appModel.resumeSessionSummary(session)
                                    }
                                    .disabled(session.sessionId == nil || session.sessionId?.isEmpty == true)
                                    Button("Fork in Terminal") {
                                        appModel.forkSessionSummary(session)
                                    }
                                    .disabled(session.sessionId == nil || session.sessionId?.isEmpty == true)
                                    Divider()
                                    Button("Reveal rollout in Finder") {
                                        appModel.revealSessionSummary(session)
                                    }
                                }
                            }
                        }
                    }
                }
                .listStyle(.sidebar)
                .overlay {
                    if appModel.sessions.isEmpty && appModel.isLoadingList {
                        ProgressView("Scanning sessions…")
                            .controlSize(.small)
                    } else if appModel.sessions.isEmpty, let error = appModel.listError {
                        ContentUnavailableView {
                            Label("Could not load sessions", systemImage: "exclamationmark.triangle")
                        } description: {
                            Text(error)
                        } actions: {
                            Button("Try Again") {
                                Task { await appModel.refreshSessions() }
                            }
                        }
                    } else if filteredSessions.isEmpty {
                        ContentUnavailableView(
                            appModel.sessions.isEmpty ? "No sessions" : "No matching sessions",
                            systemImage: appModel.sessions.isEmpty ? "tray" : "magnifyingglass",
                            description: Text(
                                appModel.sessions.isEmpty
                                    ? "Run a Codex agent. New sessions appear automatically."
                                    : "Change the search, scope, or project filter."
                            )
                        )
                    }
                }
            }
            .navigationTitle("Sessions")
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 0) {
                    Divider()
                    if appModel.canLoadMoreSessions {
                        Button {
                            Task { await appModel.loadMoreSessions() }
                        } label: {
                            if appModel.isLoadingMoreSessions {
                                ProgressView()
                                    .controlSize(.small)
                                    .frame(maxWidth: .infinity)
                            } else {
                                Label("Load 50 older sessions", systemImage: "clock.arrow.circlepath")
                                    .frame(maxWidth: .infinity)
                            }
                        }
                        .buttonStyle(.plain)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .disabled(appModel.isSessionListBusy)
                    }
                    if let error = appModel.loadMoreSessionsError {
                        Text(error)
                            .font(.caption2)
                            .foregroundStyle(.red)
                            .lineLimit(2)
                            .padding(.horizontal, 12)
                            .padding(.bottom, 6)
                    }
                    Toggle("Full turns (no highlights)", isOn: $appModel.useFullTurns)
                        .font(.caption)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                }
                .background(.bar)
                .onChange(of: appModel.useFullTurns) { _, _ in
                    Task { await appModel.reloadCurrentGraph() }
                }
            }
            .task {
                appModel.startSessionListMonitoring()
                if appModel.sessions.isEmpty {
                    await appModel.refreshSessions()
                }
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 220, max: 280)
        } content: {
            // Map / outline — takes remaining width
            outlinePane
                .navigationSplitViewColumnWidth(min: 360, ideal: 500)
        } detail: {
            // Inspector: ~22–24% of a typical window; drag freely via max
            detailPane
                .navigationSplitViewColumnWidth(min: 242, ideal: 286, max: 900)
        }
        .navigationSplitViewStyle(.balanced)
        .onChange(of: appModel.graph?.session.sessionId) { _, _ in
            // Session IDs are unique; always land on Goal when the graph changes.
            selectDefaultNode(force: true)
        }
        .onChange(of: appModel.openRolloutPath) { _, _ in
            selectDefaultNode(force: true)
        }
        .onAppear {
            selectDefaultNode(force: selectedNodeId == nil)
        }
        .confirmationDialog(
            "Send bounded session metadata to Codex?",
            isPresented: $showAITitlesPrivacyConfirmation,
            titleVisibility: .visible
        ) {
            Button("Send and create titles") {
                aiTitlesConfirmedSessionId = appModel.graph?.session.sessionId
                Task { await appModel.enhanceTitlesWithAI() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Sanitized station labels, kind/status, tool counts, and file basenames are sent through your Codex CLI login. Commands, summaries, session IDs, full paths, and tool I/O stay local. Codex runs without local or web tools.")
        }
    }

    private var sessionBrowserControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search conversations", text: $sessionSearch)
                    .textFieldStyle(.plain)
                    .onChange(of: sessionSearch) { _, query in
                        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                            return
                        }
                        Task { await appModel.loadAllSessionsForFiltering() }
                    }
                if !sessionSearch.isEmpty {
                    Button {
                        sessionSearch = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .help("Clear search")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 7))

            Picker("Session type", selection: $sessionScope) {
                ForEach(SessionScope.allCases) { scope in
                    Text(scope.rawValue).tag(scope)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .onChange(of: sessionScope) { _, scope in
                guard scope != .main else { return }
                Task { await appModel.loadAllSessionsForFiltering() }
            }

            HStack(spacing: 8) {
                Picker("Project", selection: $selectedProject) {
                    Text("All projects").tag("")
                    ForEach(availableProjects, id: \.self) { project in
                        Text(project).tag(project)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .onChange(of: selectedProject) { _, project in
                    guard !project.isEmpty else { return }
                    Task { await appModel.loadAllSessionsForFiltering() }
                }

                if appModel.canLoadMoreSessions {
                    Button {
                        Task { await appModel.loadAllSessionsForFiltering() }
                    } label: {
                        Label("Full history", systemImage: "clock.arrow.circlepath")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(appModel.isSessionListBusy)
                    .help("Load the full session index so search, scopes, and projects include older sessions")
                }

                Spacer(minLength: 0)

                if appModel.isLoadingMoreSessions && !selectedProject.isEmpty {
                    HStack(spacing: 4) {
                        ProgressView()
                            .controlSize(.mini)
                        Text("Loading older…")
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                } else {
                    Text(
                        appModel.canLoadMoreSessions
                            ? "\(filteredSessions.count) shown"
                            : "\(filteredSessions.count) total"
                    )
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(.bar)
        .disabled(appModel.isSessionListBusy)
    }

    private var availableProjects: [String] {
        Array(Set(appModel.sessions.map(\.projectName).filter { $0 != "—" }))
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    private var filteredSessions: [SessionSummary] {
        let query = sessionSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        return appModel.sessions.filter { session in
            let matchesScope: Bool
            switch sessionScope {
            case .main:
                matchesScope = !session.isSubagent
            case .all:
                matchesScope = true
            case .subagents:
                matchesScope = session.isSubagent
            }
            guard matchesScope else { return false }
            guard selectedProject.isEmpty || session.projectName == selectedProject else {
                return false
            }
            guard !query.isEmpty else { return true }
            return [
                session.title,
                appModel.listLabel(for: session),
                session.projectName,
                session.cwd ?? "",
                session.sessionId ?? "",
            ].contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    private var sessionDateSections: [SessionDateSection] {
        var sections: [SessionDateSection] = []
        var indexByID: [String: Int] = [:]
        for session in filteredSessions {
            let group = sessionDateGroup(for: session.modified)
            if let index = indexByID[group.id] {
                sections[index].sessions.append(session)
            } else {
                indexByID[group.id] = sections.count
                sections.append(SessionDateSection(id: group.id, title: group.title, sessions: [session]))
            }
        }
        return sections
    }

    private func sessionDateGroup(for date: Date) -> (id: String, title: String) {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) {
            return ("today", "Today")
        }
        if calendar.isDateInYesterday(date) {
            return ("yesterday", "Yesterday")
        }
        if let sevenDaysAgo = calendar.date(byAdding: .day, value: -7, to: .now),
           date >= sevenDaysAgo
        {
            return ("previous-seven-days", "Previous 7 Days")
        }
        let monthID = date.formatted(.dateTime.year().month(.twoDigits))
        let monthTitle = date.formatted(.dateTime.year().month(.wide))
        return (monthID, monthTitle)
    }

    /// Show current work for a live run; completed runs start at Goal.
    private func selectDefaultNode(force: Bool) {
        guard let graph = appModel.graph else {
            selectedNodeId = nil
            failedToolFocus = nil
            detailHistory = []
            return
        }
        if !force,
           let selectedNodeId,
           graph.nodes.contains(where: { $0.id == selectedNodeId })
        {
            return
        }
        detailHistory = []
        failedToolFocus = nil
        selectedNodeId = appModel.defaultSelectedNodeID
    }

    /// Selection from map / outline — replaces detail drill stack.
    private var rootSelection: Binding<String?> {
        Binding(
            get: { selectedNodeId },
            set: { newValue in
                detailHistory = []
                failedToolFocus = nil
                selectedNodeId = newValue
            }
        )
    }

    /// Drill into a child from the detail pane (keeps Back history).
    private func drillInto(_ childId: String) {
        guard childId != selectedNodeId else { return }
        if let current = selectedNodeId {
            detailHistory.append(current)
        }
        failedToolFocus = nil
        selectedNodeId = childId
    }

    private func goBackInDetail() {
        guard let previous = detailHistory.popLast() else { return }
        failedToolFocus = nil
        selectedNodeId = previous
    }

    private var backDestinationTitle: String? {
        guard let id = detailHistory.last,
              let graph = appModel.graph,
              let node = graph.nodes.first(where: { $0.id == id })
        else { return nil }
        return appModel.displayTitle(for: node)
    }

    private var bindingSelection: Binding<String?> {
        Binding(
            get: { appModel.openRolloutPath },
            set: { newValue in
                guard let newValue,
                      let session = appModel.sessions.first(where: { $0.path == newValue })
                else { return }
                Task { await appModel.openSession(session) }
            }
        )
    }

    @ViewBuilder
    private var outlinePane: some View {
        VStack(spacing: 0) {
            if let graph = appModel.graph {
                headerBar(graph)
                Divider()
            }

            if appModel.isLoadingGraph {
                ProgressView("Building run graph…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let err = appModel.graphError {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Graph error")
                            .font(.headline)
                        Text(err)
                            .font(.caption)
                            .textSelection(.enabled)
                        Text("Script: \(appModel.scriptPathDescription)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if appModel.graph == nil {
                ContentUnavailableView(
                    "No run selected",
                    systemImage: "point.3.connected.trianglepath.dotted",
                    description: Text("Pick a Codex session from the menu bar or the sidebar.")
                )
            } else {
                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        Picker("View", selection: $presentation) {
                            ForEach(Presentation.allCases) { view in
                                Text(view.rawValue).tag(view)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 260)

                        if presentation == .metro {
                            Toggle(isOn: $appModel.highlightFailures) {
                                Label("Failures", systemImage: "exclamationmark.triangle")
                            }
                            .toggleStyle(.button)
                            .controlSize(.small)
                            .help("Highlight failed work and recovery path; dim the rest")

                            Toggle(isOn: $appModel.timeScaledLayout) {
                                Label("Time scale", systemImage: "clock")
                            }
                            .toggleStyle(.button)
                            .controlSize(.small)
                            .help("Stretch the main line by wall-clock time between turns")
                        }

                        if presentation == .disk {
                            let disk = appModel.diskIndex
                            Text("\(disk.fileCount) files · \(disk.touchCount) touches")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.bar)

                    Divider()

                    Group {
                        if presentation == .metro, let graph = appModel.graph {
                            MetroMapView(
                                graph: graph,
                                selectedNodeID: rootSelection,
                                titleOverrides: appModel.aiTitles,
                                highlightFailures: appModel.highlightFailures,
                                failureHighlightIDs: appModel.failureHighlightIDs,
                                timeScaledLayout: appModel.timeScaledLayout,
                                focusRequestID: failedToolFocus?.requestID
                            )
                            // Stable per session; include AI flag so titles refresh without
                            // destroying gesture state on every unrelated redraw.
                            .id("\(graph.session.sessionId)-ai:\(appModel.hasAITitles)-t:\(appModel.timeScaledLayout)")
                        } else if presentation == .disk, let graph = appModel.graph {
                            DiskFilmstripView(
                                graph: graph,
                                disk: appModel.diskIndex,
                                selectedTouchId: $appModel.selectedDiskTouchId,
                                selectedNodeId: rootSelection
                            )
                            .id("\(graph.session.sessionId)-disk")
                        } else {
                            List(selection: rootSelection) {
                                ForEach(appModel.outlineRoots()) { row in
                                    OutlineNodeView(
                                        node: row.node,
                                        children: appModel.children(of: row.node),
                                        depth: 0
                                    )
                                }
                            }
                            .listStyle(.inset)
                            .contextMenu(forSelectionType: String.self) { selection in
                                if let id = selection.first,
                                   let graph = appModel.graph,
                                   let node = graph.nodes.first(where: { $0.id == id })
                                {
                                    agencyContextMenu(for: node)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .navigationTitle(appModel.graph?.session.title ?? "Run Map")
    }

    private func headerBar(_ graph: RunGraphPayload) -> some View {
        let s = graph.stats
        return VStack(spacing: 0) {
            HStack(spacing: 14) {
                Label(graph.session.cwd ?? "—", systemImage: "folder.fill")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .imageScale(.medium)
                Spacer(minLength: 12)
                if appModel.isLiveSession {
                    Button {
                        if let current = appModel.currentWorkNodeID {
                            detailHistory = []
                            failedToolFocus = nil
                            selectedNodeId = current
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(Color.green)
                                .frame(width: 7, height: 7)
                                .shadow(color: Color.green.opacity(0.7), radius: 3)
                            Text(appModel.isLiveRefreshing ? "UPDATING" : "LIVE")
                                .font(.caption2.weight(.bold))
                        }
                        .foregroundStyle(Color.green)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Color.green.opacity(0.12), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.green.opacity(0.28), lineWidth: 1))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Session in progress · click to jump to current work")
                    .accessibilityLabel("Live session")
                    .accessibilityHint("Jump to current work")
                }
                if appModel.hasAITitles {
                    Label("Better titles", systemImage: "sparkles")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.accentColor.opacity(0.25), lineWidth: 1))
                        .help(appModel.aiTitlesModel.map { "Cached from \($0)" } ?? "Better titles active")
                }
                statChip("wrench.and.screwdriver", s.toolCalls, tint: .orange, label: "tools")
                statChip("text.bubble", s.turnCount, tint: .blue, label: "turns")
                statChip("point.3.connected.trianglepath.dotted", s.nodeCount, tint: .indigo, label: "nodes")
                if let failed = s.failedTools, failed > 0 {
                    Button(action: jumpToFailedTool) {
                        statChip("xmark.octagon.fill", failed, tint: .red, label: "failed")
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Jump to the failed step and open its command")
                    .accessibilityLabel("\(failed) failed")
                    .accessibilityHint("Jump to the failed step and open its command")
                }

                Divider()
                    .frame(height: 26)

                Button {
                    if aiTitlesConfirmedSessionId == appModel.graph?.session.sessionId {
                        Task { await appModel.enhanceTitlesWithAI() }
                    } else {
                        showAITitlesPrivacyConfirmation = true
                    }
                } label: {
                    if appModel.isEnhancingTitles {
                        ProgressView()
                            .controlSize(.regular)
                    } else {
                        Label("Better titles", systemImage: "sparkles")
                            .labelStyle(.titleAndIcon)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(appModel.isEnhancingTitles || appModel.graph == nil)
                .help("Sends sanitized station labels, kind/status, tool counts, and file basenames to Codex; commands, summaries, session IDs, full paths, and tool I/O stay local")

                if appModel.hasAITitles {
                    Button("Clear titles") {
                        appModel.clearAITitles()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .help("Remove better titles and use heuristics again")
                }

                // Both labels always occupy space (opacity swap) so the button
                // never grows/shrinks or shifts neighboring toolbar icons.
                Button {
                    _ = appModel.resumeInTerminal()
                } label: {
                    Label("Resume", systemImage: "play.fill")
                        .labelStyle(.titleAndIcon)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(appModel.graph == nil)
                .help("Open Terminal and run `codex resume` for this session")

                Button {
                    _ = appModel.forkInTerminal()
                } label: {
                    Label("Fork", systemImage: "arrow.triangle.branch")
                        .labelStyle(.titleAndIcon)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(appModel.graph == nil)
                .help("Open Terminal and run `codex fork` (new thread, full history)")

                Button {
                    _ = appModel.copyMapMarkdownToClipboard()
                } label: {
                    let copied = appModel.markdownCopyStatus != nil
                    ZStack {
                        Label("Copy .md", systemImage: "doc.on.clipboard")
                            .labelStyle(.titleAndIcon)
                            .opacity(copied ? 0 : 1)
                        Label("Copied", systemImage: "checkmark.circle.fill")
                            .labelStyle(.titleAndIcon)
                            .opacity(copied ? 1 : 0)
                    }
                    .animation(.easeInOut(duration: 0.15), value: copied)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(appModel.graph == nil)
                .help(
                    appModel.markdownCopyError
                        ?? "Copy a Markdown handoff of this map (Mermaid topology, narrative, failures, files) for pasting into an AI agent"
                )
                .keyboardShortcut("c", modifiers: [.command, .shift])

                Button {
                    Task { await appModel.reloadCurrentGraph() }
                } label: {
                    Label("Reload", systemImage: "arrow.clockwise")
                        .labelStyle(.iconOnly)
                        .frame(minWidth: 28, minHeight: 18)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .help("Reload graph")
            }
            .controlSize(.large)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            if let err = appModel.enhanceError {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
                    .textSelection(.enabled)
            }
            if let err = appModel.childOpenError {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
                    .textSelection(.enabled)
            }
            if let err = appModel.liveTailError {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
                    .textSelection(.enabled)
            }
            if let err = appModel.agencyError {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
                    .textSelection(.enabled)
            }
            if let status = appModel.agencyStatus {
                Text(status)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
            }
        }
        .background(.bar)
    }

    private func statChip(_ systemImage: String, _ value: Int?, tint: Color, label: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.system(
                    size: systemImage == "wrench.and.screwdriver" ? 11 : 12,
                    weight: .semibold
                ))
                .foregroundStyle(tint)
                .frame(width: 16, height: 16)
            Text("\(value ?? 0) \(label)")
                .font(.caption.weight(.medium).monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(tint.opacity(0.10), in: Capsule())
        .overlay(Capsule().strokeBorder(tint.opacity(0.18), lineWidth: 1))
    }

    @ViewBuilder
    private var detailPane: some View {
        if let graph = appModel.graph,
           let id = selectedNodeId,
           let node = graph.nodes.first(where: { $0.id == id })
        {
            NodeDetailView(
                node: node,
                failedToolFocus: failedToolFocus?.nodeID == node.id ? failedToolFocus : nil,
                canGoBack: !detailHistory.isEmpty,
                backTitle: backDestinationTitle,
                onBack: goBackInDetail,
                onDrillInto: drillInto,
                onOpenDiskTouch: { touch in
                    appModel.selectDiskTouch(touch)
                    presentation = .disk
                }
            )
        } else if appModel.graph != nil {
            ContentUnavailableView(
                "Select a node",
                systemImage: "sidebar.right",
                description: Text("Click a station in the metro map or a node in the outline.")
            )
        } else {
            Color.clear
        }
    }

    private func jumpToFailedTool() {
        guard let graph = appModel.graph else { return }
        let nodeWithFailedTool = graph.nodes.first { node in
            node.toolIO.contains { $0.status?.lowercased() == "failed" }
        }
        guard let targetNode = nodeWithFailedTool
            ?? graph.nodes.first(where: { $0.status.lowercased() == "failed" })
        else { return }

        let failedEntry = targetNode.toolIO.first {
            $0.status?.lowercased() == "failed"
        }
        presentation = .metro
        detailHistory = []
        selectedNodeId = targetNode.id
        failedToolFocus = FailedToolFocus(
            nodeID: targetNode.id,
            entryID: failedEntry?.id,
            requestID: UUID()
        )
    }
}

struct OutlineNodeView: View {
    let node: GraphNode
    let children: [GraphNode]
    let depth: Int

    @EnvironmentObject private var appModel: AppModel

    var body: some View {
        if children.isEmpty {
            nodeLabel(node)
                .tag(node.id)
        } else {
            DisclosureGroup {
                ForEach(children) { child in
                    OutlineNodeView(
                        node: child,
                        children: appModel.children(of: child),
                        depth: depth + 1
                    )
                }
            } label: {
                nodeLabel(node)
            }
            .tag(node.id)
        }
    }

    private func nodeLabel(_ node: GraphNode) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: node.systemImage)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(color(for: node))
                .frame(width: 24, height: 24)
                .background(
                    color(for: node).opacity(0.12),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
            Text(node.statusSymbol)
                .font(.caption.monospaced())
                .foregroundStyle(node.status == "failed" ? .red : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(appModel.displayTitle(for: node))
                    .font(node.kind == "goal" || node.kind == "turn" ? .body : .callout)
                    .lineLimit(2)
                HStack(spacing: 8) {
                    Text(node.kind)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    if node.toolCalls > 0 {
                        Text("tools \(node.toolCalls)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                    if !node.files.isEmpty {
                        Text("files \(node.files.count)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                    Text(shortTime(node.tsStart))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.quaternary)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func color(for node: GraphNode) -> Color {
        switch node.kind {
        case "goal": return .accentColor
        case "edit": return .orange
        case "verify": return node.status == "failed" ? .red : .green
        case "subagent": return .purple
        case "explore": return .blue
        case "failed": return .red
        default: return .secondary
        }
    }

    private func shortTime(_ iso: String) -> String {
        // 2026-02-09T13:59:04.585Z → 02-09 13:59
        if iso.count >= 16 {
            let date = iso.dropFirst(5).prefix(5)
            let time = iso.dropFirst(11).prefix(5)
            return "\(date) \(time)"
        }
        return iso
    }
}

@ViewBuilder
@MainActor
func agencyContextMenu(for node: GraphNode) -> some View {
    // Full set for right-click on map/outline (no primary buttons nearby).
    AgencyPrimaryMenuButtons(node: node)
    Divider()
    AgencySecondaryMenuButtons(node: node)
}

/// Resume / Fork / Fork from here — primary launch actions.
struct AgencyPrimaryMenuButtons: View {
    let node: GraphNode
    @EnvironmentObject private var appModel: AppModel

    var body: some View {
        Button("Resume in Terminal") {
            _ = appModel.resumeInTerminal(node: node)
        }
        Button("Fork in Terminal") {
            _ = appModel.forkInTerminal(node: node)
        }
        Button("Fork from here…") {
            Task { await appModel.forkFromHere(node: node) }
        }
    }
}

/// Clipboard / Finder helpers — not shown as primary inspector buttons.
struct AgencySecondaryMenuButtons: View {
    let node: GraphNode
    @EnvironmentObject private var appModel: AppModel

    var body: some View {
        Button("Copy resume command") {
            _ = appModel.copyLaunchCommand(.resume, node: node)
        }
        Button("Copy fork command") {
            _ = appModel.copyLaunchCommand(.fork, node: node)
        }
        Button("Copy station handoff") {
            _ = appModel.copyStationHandoff(node: node)
        }
        Divider()
        Button("Reveal rollout in Finder") {
            _ = appModel.revealRolloutInFinder()
        }
    }
}

struct NodeDetailView: View {
    let node: GraphNode
    let failedToolFocus: FailedToolFocus?
    let canGoBack: Bool
    let backTitle: String?
    let onBack: () -> Void
    let onDrillInto: (String) -> Void
    /// Open the center Disk filmstrip focused on a patch touch.
    var onOpenDiskTouch: (DiskTouch) -> Void = { _ in }
    @EnvironmentObject private var appModel: AppModel
    @State private var expandMessage = false
    @State private var expandOutcome = false
    @State private var expandFiles = false
    @State private var expandCommands = false
    /// Height of the right detail panel (for the 20% message budget).
    @State private var panelHeight: CGFloat = 640

    /// How many list rows to show before requiring roll-down.
    private let listPreviewCount = 6

    /// Grouped patch touches for the Disk section (one row per path).
    private struct DiskFileGroup: Identifiable {
        var id: String { path }
        let path: String
        let fileName: String
        let touches: [DiskTouch]
        /// Dominant op for the badge (delete > add > update).
        let primaryOp: String
    }

    var body: some View {
        let children = appModel.children(of: node)
        let kindTint = NodeDetailStyle.color(for: node)
        let mapTitle = appModel.displayTitle(for: node)
        let headerTitle = NodeDetailStyle.inspectorTitle(from: mapTitle)
        let fullMessage = NodeDetailStyle.primaryMessage(for: node)
        let stationTouches = appModel.diskTouches(
            forNodeId: node.id,
            includeDescendants: node.kind == "turn"
                || node.kind == "goal"
                || node.kind == "plan_step"
        )
        let diskGroups = Self.groupDiskTouches(stationTouches)
        let durationText = node.durationLabel
        let hasDuration = durationText != "—" && !durationText.isEmpty

        return ScrollViewReader { scrollProxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                // MARK: Parent run (when viewing a child sub-agent session)
                if let parent = appModel.sessionNavStack.last {
                    Button {
                        Task { await appModel.popSessionNavigation() }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "chevron.left")
                                .font(.body.weight(.semibold))
                            Text("Back to parent run")
                                .font(.body.weight(.medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(appModel.isLoadingGraph)
                    .help("Return to parent: \(parent.title)")
                }

                // MARK: Back (when drilled into a child from Contained work / tool groups)
                if canGoBack {
                    Button(action: onBack) {
                        HStack(spacing: 6) {
                            Image(systemName: "chevron.left")
                                .font(.body.weight(.semibold))
                            Text(backTitle.map { "Back to \($0)" } ?? "Back")
                                .font(.body.weight(.medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Return to the previous detail view")
                    .keyboardShortcut("[", modifiers: .command)
                }

                // MARK: Header chips
                HStack(spacing: 10) {
                    Label(NodeDetailStyle.kindLabel(for: node), systemImage: node.systemImage)
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(kindTint.opacity(0.16), in: Capsule())
                        .overlay(Capsule().strokeBorder(kindTint.opacity(0.25), lineWidth: 1))
                        .foregroundStyle(kindTint)

                    Spacer(minLength: 8)

                    Label(NodeDetailStyle.statusLabel(node.status), systemImage: statusIcon)
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(statusColor.opacity(0.16), in: Capsule())
                        .overlay(Capsule().strokeBorder(statusColor.opacity(0.25), lineWidth: 1))
                        .foregroundStyle(statusColor)
                        .id("node-status")
                }

                // Station title without kind prefix (chip already shows kind).
                if !headerTitle.isEmpty {
                    Text(headerTitle)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }

                // Quiet duration line under the title (not a heavy card).
                if hasDuration {
                    HStack(spacing: 6) {
                        Image(systemName: "clock")
                            .font(.caption.weight(.semibold))
                        Text(durationText)
                            .font(.caption.weight(.semibold).monospacedDigit())
                        if let end = node.tsEnd {
                            Text("· \(shortClock(node.tsStart)) → \(shortClock(end))")
                                .font(.caption.monospacedDigit())
                        }
                    }
                    .foregroundStyle(.secondary)
                }

                // MARK: Agent actions — top of panel so launch is always one glance away
                agentActionsBlock

                // MARK: User message / details
                if !fullMessage.isEmpty {
                    CollapsibleMessageCard(
                        sectionTitle: NodeDetailStyle.messageSectionTitle(for: node),
                        message: fullMessage,
                        panelHeight: panelHeight,
                        projectCwd: appModel.graph?.session.cwd,
                        expanded: $expandMessage
                    )
                }

                // MARK: Outcome
                if let summary = node.summaryText, !summary.isEmpty {
                    CollapsibleMessageCard(
                        sectionTitle: "Outcome",
                        message: summary,
                        panelHeight: panelHeight,
                        projectCwd: appModel.graph?.session.cwd,
                        expanded: $expandOutcome
                    )
                }

                // MARK: Contained work (cluster → every collapsed tool group)
                if !children.isEmpty {
                    let sectionTitle = node.kind == "cluster" ? "Tool groups" : "Contained work"
                    detailSection(title: sectionTitle, systemImage: "point.3.connected.trianglepath.dotted", tint: .indigo) {
                        VStack(spacing: 8) {
                            ForEach(children) { child in
                                Button {
                                    onDrillInto(child.id)
                                } label: {
                                    detailRow(
                                        icon: child.systemImage,
                                        iconColor: NodeDetailStyle.color(for: child),
                                        showsChevron: true
                                    ) {
                                        containedWorkRowLabel(child: child, parentMessage: fullMessage)
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                // MARK: Tool I/O
                if !node.toolIO.isEmpty {
                    ToolIOSection(
                        entries: node.toolIO,
                        failedToolFocus: failedToolFocus,
                        onFocusedEntryReady: { entryID in
                            withAnimation(.easeInOut(duration: 0.2)) {
                                scrollProxy.scrollTo("toolio-entry-\(entryID)", anchor: .center)
                            }
                        }
                    )
                }

                // MARK: Subagent jump
                if let childId = node.childSessionId, !childId.isEmpty {
                    detailSection(title: "Subagent session", systemImage: "person.2", tint: .purple) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(childId)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                                .foregroundStyle(.secondary)
                            Button {
                                Task {
                                    await appModel.openChildSession(
                                        id: childId,
                                        fromNodeTitle: appModel.displayTitle(for: node)
                                    )
                                }
                            } label: {
                                Label("Open child session", systemImage: "arrow.right.circle")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    }
                }

                // MARK: Disk changes — one row per file
                if !diskGroups.isEmpty {
                    let fileWord = diskGroups.count == 1 ? "file" : "files"
                    let touchTotal = stationTouches.count
                    let scopeNote: String = {
                        if node.kind == "goal" || node.kind == "turn" || node.kind == "plan_step" {
                            return node.kind == "goal" ? "In this run" : "At this station"
                        }
                        return ""
                    }()
                    detailSection(
                        title: "Disk changes · \(diskGroups.count) \(fileWord)",
                        systemImage: "externaldrive",
                        tint: .mint
                    ) {
                        VStack(alignment: .leading, spacing: 8) {
                            if !scopeNote.isEmpty || touchTotal > diskGroups.count {
                                Text(
                                    [
                                        scopeNote,
                                        touchTotal > diskGroups.count
                                            ? "\(touchTotal) patch touch\(touchTotal == 1 ? "" : "es")"
                                            : "",
                                    ]
                                    .filter { !$0.isEmpty }
                                    .joined(separator: " · ")
                                )
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }

                            ForEach(diskGroups.prefix(8)) { group in
                                Button {
                                    if let first = group.touches.first {
                                        onOpenDiskTouch(first)
                                    }
                                } label: {
                                    HStack(spacing: 8) {
                                        Text(String(group.primaryOp.prefix(3)).uppercased())
                                            .font(.caption2.weight(.bold).monospaced())
                                            .foregroundStyle(diskOpColor(group.primaryOp))
                                            .frame(width: 36, alignment: .leading)
                                        Text(group.fileName)
                                            .font(.body.monospaced())
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        if group.touches.count > 1 {
                                            Text("· \(group.touches.count)")
                                                .font(.caption.weight(.semibold).monospacedDigit())
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer(minLength: 4)
                                        Image(systemName: "chevron.right")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.tertiary)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .help("Open in Disk view")
                            }

                            if diskGroups.count > 8 {
                                Text("+\(diskGroups.count - 8) more in Disk view")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                }

                // MARK: Files (paths referenced by the station)
                if !node.files.isEmpty {
                    detailSection(title: "Files", systemImage: "doc.text", tint: .teal) {
                        collapsibleStringList(
                            items: node.files,
                            expanded: $expandFiles,
                            icon: "doc",
                            emptyLabel: "files"
                        ) { f in
                            Button {
                                _ = TerminalLauncher.openProjectPath(
                                    f,
                                    projectCwd: appModel.graph?.session.cwd
                                )
                            } label: {
                                Text(f)
                                    .font(.body.monospaced())
                                    .foregroundStyle(Color.accentColor)
                                    .lineLimit(2)
                                    .truncationMode(.middle)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .onContinuousHover { phase in
                                switch phase {
                                case .active:
                                    NSCursor.pointingHand.set()
                                case .ended:
                                    NSCursor.arrow.set()
                                }
                            }
                            .help("Open in default app")
                            .contextMenu {
                                Button("Reveal in Finder") {
                                    _ = TerminalLauncher.revealProjectPath(
                                        f,
                                        projectCwd: appModel.graph?.session.cwd
                                    )
                                }
                                Button("Copy path") {
                                    _ = TerminalLauncher.copyToPasteboard(f)
                                }
                            }
                        }
                    }
                }

                // MARK: Commands
                if !node.sampleCommands.isEmpty {
                    detailSection(title: "Commands", systemImage: "terminal", tint: .primary) {
                        collapsibleStringList(
                            items: node.sampleCommands,
                            expanded: $expandCommands,
                            icon: "terminal",
                            emptyLabel: "commands"
                        ) { c in
                            Text(c)
                                .font(.body.monospaced())
                                .textSelection(.enabled)
                                .lineLimit(expandCommands ? 6 : 2)
                                .truncationMode(.tail)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }

                // MARK: Tool calls — only when this station itself invoked tools
                if node.toolCalls > 0 {
                    detailSection(title: "Tool calls", systemImage: "wrench.and.screwdriver", tint: .orange) {
                        Text("\(node.toolCalls)")
                            .font(.title3.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                }
                .padding(22)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .task(id: failedToolFocus?.requestID) {
                guard failedToolFocus != nil, failedToolFocus?.entryID == nil else { return }
                await Task.yield()
                withAnimation(.easeInOut(duration: 0.2)) {
                    scrollProxy.scrollTo("node-status", anchor: .top)
                }
            }
        }
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear { panelHeight = geo.size.height }
                    .onChange(of: geo.size.height) { _, h in
                        if h > 1 { panelHeight = h }
                    }
            }
        )
        .background(Color(nsColor: .windowBackgroundColor))
        .navigationTitle(NodeDetailStyle.kindLabel(for: node))
        .onChange(of: node.id) { _, _ in
            expandMessage = false
            expandOutcome = false
            expandFiles = false
            expandCommands = false
        }
    }

    // MARK: - Compact agent actions

    private var agentActionsBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button {
                    _ = appModel.resumeInTerminal(node: node)
                } label: {
                    Label("Resume", systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .help(
                    "Continue this Codex session in Terminal "
                        + "(`codex resume`). Subagent stations open the child session."
                )

                Button {
                    _ = appModel.forkInTerminal(node: node)
                } label: {
                    Label("Fork", systemImage: "arrow.triangle.branch")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .help(
                    "New Codex thread with the full session history "
                        + "(`codex fork`). Original session is unchanged."
                )

                Menu {
                    Button {
                        Task { await appModel.forkFromHere(node: node) }
                    } label: {
                        Label("Fork from here…", systemImage: "arrow.uturn.backward")
                    }
                    .disabled(appModel.isForkingFromHere)

                    Divider()
                    AgencySecondaryMenuButtons(node: node)
                } label: {
                    Text("More")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .menuStyle(.borderedButton)
                .controlSize(.large)
                .frame(maxWidth: .infinity)
                .help("Fork from here, copy commands, or reveal the rollout")
            }

            Text("Conversation only — working tree is not rewound to this point.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.65))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.05), lineWidth: 1)
        )
    }

    /// Contained-work row: prefer structural label for turns that echo the parent prompt.
    @ViewBuilder
    private func containedWorkRowLabel(child: GraphNode, parentMessage: String) -> some View {
        let childTitle = appModel.displayTitle(for: child)
        let structural = NodeDetailStyle.structuralLabel(for: child)
        let echoesParent = !parentMessage.isEmpty
            && (StationTitle.similar(childTitle, parentMessage)
                || parentMessage.hasPrefix(childTitle.trimmingCharacters(in: CharacterSet(charactersIn: "…."))))
        let preferStructural = child.kind == "turn" && (echoesParent || childTitle.count > 42)

        if preferStructural {
            Text(structural)
                .font(.body.weight(.medium))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            if !echoesParent, !childTitle.isEmpty, childTitle != structural {
                Text(childTitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            Text(NodeDetailStyle.inspectorTitle(from: childTitle))
                .font(.body.weight(.medium))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.leading)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(structural)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }

        if let cmd = child.sampleCommands.first, !cmd.isEmpty {
            Text(cmd)
                .font(.caption.monospaced())
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Collapse patch touches into one row per path (chronological).
    private static func groupDiskTouches(_ touches: [DiskTouch]) -> [DiskFileGroup] {
        var order: [String] = []
        var buckets: [String: [DiskTouch]] = [:]
        for touch in touches {
            if buckets[touch.path] == nil {
                order.append(touch.path)
                buckets[touch.path] = []
            }
            buckets[touch.path, default: []].append(touch)
        }
        return order.compactMap { path in
            guard let list = buckets[path], !list.isEmpty else { return nil }
            let ops = Set(list.map { $0.op.lowercased() })
            let primary: String
            if ops.contains("delete") { primary = "delete" }
            else if ops.contains("add") { primary = "add" }
            else { primary = list.last?.op ?? "update" }
            return DiskFileGroup(
                path: path,
                fileName: list[0].fileName,
                touches: list,
                primaryOp: primary
            )
        }
    }

    // MARK: - Subviews

    /// List of strings with a roll-down / roll-up control once the list exceeds
    /// `listPreviewCount` rows so long file/command lists don't dominate the panel.
    @ViewBuilder
    private func collapsibleStringList<Row: View>(
        items: [String],
        expanded: Binding<Bool>,
        icon: String,
        emptyLabel: String,
        @ViewBuilder row: @escaping (String) -> Row
    ) -> some View {
        let overflow = items.count > listPreviewCount
        let visible = (expanded.wrappedValue || !overflow)
            ? items
            : Array(items.prefix(listPreviewCount))
        let hiddenCount = items.count - listPreviewCount

        VStack(spacing: 8) {
            ForEach(Array(visible.enumerated()), id: \.offset) { _, item in
                detailRow(icon: icon, iconColor: .secondary, showsChevron: false) {
                    row(item)
                }
            }

            if overflow {
                Button {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.88)) {
                        expanded.wrappedValue.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: expanded.wrappedValue ? "chevron.up" : "chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                        Text(
                            expanded.wrappedValue
                                ? "Roll up"
                                : "Roll down · \(hiddenCount) more \(emptyLabel)"
                        )
                        .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(
                        Color.secondary.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .help(
                    expanded.wrappedValue
                        ? "Show fewer \(emptyLabel)"
                        : "Show all \(items.count) \(emptyLabel)"
                )
            }
        }
    }

    private func detailSection<Content: View>(
        title: String,
        systemImage: String,
        tint: Color = .secondary,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            // Fixed icon badge so every section header lines up (Tool calls / Commands / …)
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: systemImage)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 24, height: 24, alignment: .center)
                    .background(
                        tint.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                Text(title)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Spacer(minLength: 0)
            }
            // Full-width body — same horizontal inset as the card (no extra left-only pad)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.04), radius: 2, y: 1)
    }

    private func diskOpColor(_ op: String) -> Color {
        switch op.lowercased() {
        case "add": return .green
        case "delete": return .red
        default: return .orange
        }
    }

    /// Shared row chrome: icon + content + optional chevron, all vertically centered.
    private func detailRow<Content: View>(
        icon: String,
        iconColor: Color,
        showsChevron: Bool,
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(iconColor)
                .frame(width: 28, height: 28, alignment: .center)
                .background(iconColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .frame(width: 16, height: 16, alignment: .center)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .center)
        .background(
            Color.secondary.opacity(0.08),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var statusColor: Color {
        NodeDetailStyle.statusColor(node.status)
    }

    private var statusIcon: String {
        switch node.status {
        case "done", "ok": return "checkmark.circle.fill"
        case "failed": return "xmark.octagon.fill"
        case "active": return "bolt.fill"
        case "aborted": return "stop.circle.fill"
        default: return "questionmark.circle"
        }
    }

    private func shortClock(_ iso: String) -> String {
        guard iso.count >= 16 else { return iso }
        return String(iso.dropFirst(11).prefix(5))
    }
}

// MARK: - Tool I/O section (collapsible)

private struct ToolIOSection: View {
    let entries: [ToolIOEntry]
    let failedToolFocus: FailedToolFocus?
    let onFocusedEntryReady: (String) -> Void
    @AppStorage("ToolIOSectionExpanded") private var sectionExpanded = true
    /// Bumped to force all child cards back to rolled-up state.
    @State private var collapseEpoch = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Prefer a single row; when the inspector is narrow, stack so
            // "Tool I/O" never wraps one character per line.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 8) {
                    sectionToggle
                    Spacer(minLength: 4)
                    if sectionExpanded { collapseAllButton }
                }
                VStack(alignment: .leading, spacing: 8) {
                    sectionToggle
                    if sectionExpanded {
                        collapseAllButton
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
            }

            // Keep a persistent clipping viewport around the animated list. Without
            // it, SwiftUI continues drawing removed rows above the shrinking section.
            VStack(spacing: 0) {
                if sectionExpanded {
                    VStack(spacing: 8) {
                        ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                            ToolIOCard(
                                entry: entry,
                                index: index + 1,
                                collapseEpoch: collapseEpoch,
                                focusRequestID: failedToolFocus?.entryID == entry.id
                                    ? failedToolFocus?.requestID
                                    : nil,
                                onFocusReady: {
                                    onFocusedEntryReady(entry.id)
                                }
                            )
                            .id("toolio-entry-\(entry.id)")
                        }
                    }
                    .padding(.top, 12)
                    .transition(.move(edge: .top))
                }
            }
            .clipped()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.04), radius: 2, y: 1)
        .task(id: failedToolFocus?.requestID) {
            guard failedToolFocus?.entryID != nil else { return }
            sectionExpanded = true
        }
    }

    private var sectionToggle: some View {
        Button {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.88)) {
                sectionExpanded.toggle()
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "doc.plaintext")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24, alignment: .center)
                    .background(
                        Color.secondary.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                Text("Tool I/O")
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Text("\(entries.count)")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.12), in: Capsule())
                    .fixedSize(horizontal: true, vertical: false)
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(sectionExpanded ? 0 : -90))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(sectionExpanded ? "Roll up Tool I/O" : "Expand Tool I/O")
        .layoutPriority(1)
    }

    private var collapseAllButton: some View {
        Button("Collapse all") {
            withAnimation(.easeInOut(duration: 0.15)) {
                collapseEpoch += 1
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .help("Roll up every expanded input/output in this list")
        .fixedSize(horizontal: true, vertical: false)
    }
}

private struct ToolIOCard: View {
    let entry: ToolIOEntry
    let index: Int
    /// When this changes, force this card back to rolled-up.
    let collapseEpoch: Int
    let focusRequestID: UUID?
    let onFocusReady: () -> Void

    /// Output is shown by default (what the tool produced); Input on demand.
    @State private var showInput = false
    @State private var showOutput = true

    private var isExpanded: Bool { showInput || showOutput }

    private var hasInput: Bool { !(ToolIOFormatter.displayText(entry.input).isEmpty) }
    private var hasOutput: Bool { !(ToolIOFormatter.displayText(entry.output).isEmpty) }

    /// Executable / tool identity (first token or family) — stays stable when I/O expands.
    private var toolName: String {
        let command = entry.command?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let first = command.split(whereSeparator: \.isWhitespace).first, !first.isEmpty {
            // Drop path prefixes: `/usr/bin/scp` → `scp`
            let base = URL(fileURLWithPath: String(first)).lastPathComponent
            return base.isEmpty ? String(first) : base
        }
        let family = entry.family?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !family.isEmpty, family.lowercased() != "other" {
            return family
        }
        return family.isEmpty ? "tool" : family
    }

    /// Arguments / remainder of the command line (empty when nothing useful remains).
    private var toolDetail: String {
        let command = entry.command?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !command.isEmpty else { return "" }
        let parts = command.split(whereSeparator: \.isWhitespace).map(String.init)
        guard parts.count > 1 else { return "" }
        return parts.dropFirst().joined(separator: " ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Header: index badge | tool name (+ args when rolled up) | status | collapse
            // Long shell lines live in the Input block — never jammed into the title row.
            HStack(alignment: .center, spacing: 10) {
                Text("\(index)")
                    .font(.caption2.weight(.bold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .background(
                        Color.secondary.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )

                VStack(alignment: .leading, spacing: 2) {
                    Text(toolName)
                        .font(.callout.weight(.semibold).monospaced())
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    // Args under the tool name when Input is not open (avoids duplicating the box).
                    if !showInput, !toolDetail.isEmpty {
                        Text(toolDetail)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if let status = entry.status {
                    Text(status)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(statusColor(status).opacity(0.15), in: Capsule())
                        .foregroundStyle(statusColor(status))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                if isExpanded {
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            showInput = false
                            showOutput = false
                        }
                    } label: {
                        Image(systemName: "chevron.up")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 26, height: 26)
                            .background(Color.secondary.opacity(0.12), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Roll up this tool call")
                    .fixedSize()
                }
            }

            let inputPreview = ToolIOFormatter.preview(entry.input)
            let outputPreview = ToolIOFormatter.preview(entry.output)

            if !hasInput && !hasOutput {
                Text("No I/O captured")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            } else {
                // Only "Show …" controls live outside the boxes. Hide lives in the
                // Input/Output chrome so it sits with the content it collapses.
                let needsShowInput = hasInput && !showInput
                let needsShowOutput = hasOutput && !showOutput
                if needsShowInput || needsShowOutput {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            if needsShowInput { ioToggle(kind: .input, compact: false) }
                            if needsShowOutput { ioToggle(kind: .output, compact: false) }
                            Spacer(minLength: 0)
                        }
                        HStack(spacing: 8) {
                            if needsShowInput { ioToggle(kind: .input, compact: true) }
                            if needsShowOutput { ioToggle(kind: .output, compact: true) }
                            Spacer(minLength: 0)
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            if needsShowInput { ioToggle(kind: .input, compact: false) }
                            if needsShowOutput { ioToggle(kind: .output, compact: false) }
                        }
                    }
                }

                // One-line previews when rolled up so you know what’s inside.
                if !showInput, hasInput, !inputPreview.isEmpty {
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) { showInput = true }
                    } label: {
                        Text(inputPreview)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Show input")
                }
                if !showOutput, hasOutput, !outputPreview.isEmpty {
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) { showOutput = true }
                    } label: {
                        Text(outputPreview)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Show output")
                }
            }

            if showInput, hasInput, let input = entry.input {
                ioBlock(kind: .input, text: input, tint: .blue) {
                    withAnimation(.easeInOut(duration: 0.15)) { showInput = false }
                }
            }
            if showOutput, hasOutput, let output = entry.output {
                ioBlock(kind: .output, text: output, tint: .green) {
                    withAnimation(.easeInOut(duration: 0.15)) { showOutput = false }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        // The card shrinks while an I/O block is removed. Clip to that animated
        // boundary so selectable text cannot paint over neighboring rows.
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onChange(of: collapseEpoch) { _, _ in
            showInput = false
            showOutput = false
        }
        .onChange(of: entry.id) { _, _ in
            // New entry: prefer Output; fall back to Input if there is no output.
            applyDefaultExpansion()
        }
        .onAppear {
            applyDefaultExpansion()
        }
        .task(id: focusRequestID) {
            guard focusRequestID != nil else { return }
            showInput = hasInput
            showOutput = hasOutput
            await Task.yield()
            onFocusReady()
        }
    }

    /// Default open pane: Output when present, otherwise Input.
    private func applyDefaultExpansion() {
        if hasOutput {
            showInput = false
            showOutput = true
        } else if hasInput {
            showInput = true
            showOutput = false
        } else {
            showInput = false
            showOutput = false
        }
    }

    private enum IOKind {
        case input, output

        var title: String {
            switch self {
            case .input: return "Input"
            case .output: return "Output"
            }
        }

        var hideLabel: String {
            switch self {
            case .input: return "Hide input"
            case .output: return "Hide output"
            }
        }

        var showLabel: String {
            switch self {
            case .input: return "Show input"
            case .output: return "Show output"
            }
        }

        var shortShowLabel: String {
            switch self {
            case .input: return "Input"
            case .output: return "Output"
            }
        }
    }

    /// Outside the box: only used to *show* a rolled-up pane.
    private func ioToggle(kind: IOKind, compact: Bool) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.15)) {
                switch kind {
                case .input: showInput = true
                case .output: showOutput = true
                }
            }
        } label: {
            Label(compact ? kind.shortShowLabel : kind.showLabel, systemImage: "chevron.down")
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .help(kind.showLabel)
    }

    /// Input/Output pane: hide control lives in the box header next to the title.
    private func ioBlock(kind: IOKind, text: String, tint: Color, onCollapse: @escaping () -> Void) -> some View {
        let readable = ToolIOFormatter.displayText(text)
        let lineCount = max(1, readable.split(whereSeparator: \.isNewline).count)
        // Compact fixed height so long commands don't dominate the inspector.
        // Use a *fixed* height (not maxHeight): on macOS, ScrollView + tall Text
        // often ignores maxHeight and grows with content.
        let maxBodyHeight: CGFloat = 90
        let lineHeight: CGFloat = 15
        // Estimate wrapped height for long single-line shells (~70 chars/line).
        let approxWrappedLines = max(lineCount, (readable.count + 69) / 70)
        let estimated = CGFloat(min(approxWrappedLines, 6)) * lineHeight + 8
        let bodyHeight = min(maxBodyHeight, max(48, estimated))
        let isClipped = approxWrappedLines > 6 || lineCount > 6 || readable.count > 420
        let paneCorner: CGFloat = 8
        let bodyCorner: CGFloat = 6

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(kind.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(tint)
                    .lineLimit(1)
                Text("\(lineCount) line\(lineCount == 1 ? "" : "s")")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 4)
                // Hide control sits in the box chrome (not a free-floating row above).
                Button(action: onCollapse) {
                    Label(kind.hideLabel, systemImage: "chevron.up")
                        .labelStyle(.titleAndIcon)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(.borderless)
                .font(.caption.weight(.semibold))
                .foregroundStyle(tint)
                .help(kind.hideLabel)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(tint.opacity(0.12), in: Capsule())
            }

            if readable.isEmpty {
                Text("(empty)")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .italic()
            } else {
                // AppKit scroll view with a true capsule knob (SwiftUI's scroller
                // flattens against the right clip edge).
                RoundedIOTextScrollView(text: readable, cornerRadius: bodyCorner)
                    .frame(height: bodyHeight)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .background(
                        Color.primary.opacity(0.04),
                        in: RoundedRectangle(cornerRadius: bodyCorner, style: .continuous)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: bodyCorner, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: bodyCorner, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
                    )
                if isClipped {
                    Text("Scroll for full content")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: paneCorner, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: paneCorner, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: paneCorner, style: .continuous)
                .strokeBorder(tint.opacity(0.15), lineWidth: 1)
        )
    }

    private func statusColor(_ status: String) -> Color {
        switch status {
        case "failed": return .red
        case "done", "ok": return .green
        default: return .secondary
        }
    }
}

/// Selectable monospaced text in a rounded pane with a fully capsule-shaped overlay knob.
private struct RoundedIOTextScrollView: NSViewRepresentable {
    let text: String
    var cornerRadius: CGFloat = 6

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        // Knob floats inside the rounded clip; keep a clear gap from the text.
        scrollView.scrollerInsets = NSEdgeInsets(top: 6, left: 0, bottom: 6, right: 4)
        scrollView.automaticallyAdjustsContentInsets = false
        // Reserve room on the trailing edge so glyphs never crowd the capsule scroller.
        scrollView.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 16)

        let scroller = FullyRoundedScroller()
        scroller.controlSize = .small
        scroller.scrollerStyle = .overlay
        scrollView.verticalScroller = scroller

        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.textColor = NSColor.labelColor
        textView.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        // Extra trailing pad (width is applied on both sides; contentInsets adds more on the right).
        textView.textContainerInset = NSSize(width: 10, height: 8)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.containerSize = NSSize(
            width: 0,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.string = text

        scrollView.documentView = textView
        context.coordinator.textView = textView

        scrollView.wantsLayer = true
        scrollView.layer?.cornerRadius = cornerRadius
        scrollView.layer?.masksToBounds = true
        scrollView.layer?.cornerCurve = .continuous
        scrollView.contentView.wantsLayer = true
        scrollView.contentView.layer?.cornerRadius = cornerRadius
        scrollView.contentView.layer?.masksToBounds = true
        scrollView.contentView.layer?.cornerCurve = .continuous

        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        scrollView.layer?.cornerRadius = cornerRadius
        scrollView.contentView.layer?.cornerRadius = cornerRadius
        if let textView = context.coordinator.textView, textView.string != text {
            textView.string = text
        }
        // Keep custom scroller if AppKit replaces it.
        if !(scrollView.verticalScroller is FullyRoundedScroller) {
            let scroller = FullyRoundedScroller()
            scroller.controlSize = .small
            scroller.scrollerStyle = .overlay
            scrollView.verticalScroller = scroller
        }
        scrollView.scrollerStyle = .overlay
        scrollView.scrollerInsets = NSEdgeInsets(top: 6, left: 0, bottom: 6, right: 4)
        scrollView.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 16)
    }

    final class Coordinator {
        var textView: NSTextView?
    }
}

/// Vertical overlay scroller drawn as a true capsule (rounded on every side).
private final class FullyRoundedScroller: NSScroller {
    override class var isCompatibleWithOverlayScrollers: Bool { true }

    override class func scrollerWidth(
        for controlSize: NSControl.ControlSize,
        scrollerStyle: NSScroller.Style
    ) -> CGFloat {
        9
    }

    override func draw(_ dirtyRect: NSRect) {
        // No track — only the floating knob.
        drawKnob()
    }

    override func drawKnob() {
        var knob = rect(for: .knob)
        guard knob.width > 0, knob.height > 0 else { return }

        // Narrow pill inset from the scroller bounds so both long sides stay curved.
        let targetWidth: CGFloat = 5
        let dx = max(0, (knob.width - targetWidth) / 2)
        knob = knob.insetBy(dx: dx, dy: 1)
        let radius = knob.width / 2
        let path = NSBezierPath(roundedRect: knob, xRadius: radius, yRadius: radius)

        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let alpha: CGFloat = isDark ? 0.55 : 0.40
        NSColor.secondaryLabelColor.withAlphaComponent(alpha).setFill()
        path.fill()
    }

    override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {
        // Transparent slot — avoid the square track that flattens against the pane edge.
    }
}

// MARK: - Markdown text

/// Renders markdown for inspector body copy (user messages, outcomes).
///
/// SwiftUI `Text` + `AttributedString(markdown:)` with **full** block syntax is a
/// poor fit for multi-paragraph agent replies: list/paragraph presentation intents
/// are often flattened. We normalize block structure ourselves, parse **inline**
/// markdown only while preserving whitespace, and render fenced code blocks
/// (```text diagrams, trees, patches) as monospaced preformatted panes so
/// newlines and box-drawing characters survive. GFM pipe tables are extracted
/// and drawn as real grids (not raw `|` source).
private struct MarkdownText: View {
    let source: String
    var baseFont: Font = .body
    /// Session project root — used to resolve relative file links in outcomes.
    var projectCwd: String? = nil

    init(_ source: String, baseFont: Font = .body, projectCwd: String? = nil) {
        self.source = source
        self.baseFont = baseFont
        self.projectCwd = projectCwd
    }

    private enum Segment: Identifiable {
        case prose(String)
        case code(language: String, body: String)
        case table(headers: [String], rows: [[String]])

        var id: String {
            switch self {
            case .prose(let text): return "p-\(text.hashValue)"
            case .code(let language, let body): return "c-\(language.hashValue)-\(body.hashValue)"
            case .table(let headers, let rows):
                return "t-\(headers.joined().hashValue)-\(rows.count)-\((rows.first?.joined() ?? "").hashValue)"
            }
        }
    }

    var body: some View {
        let parts = Self.segments(from: source)
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                switch part {
                case .prose(let text):
                    proseBlock(text)
                case .code(let language, let body):
                    codeBlock(language: language, body: body)
                case .table(let headers, let rows):
                    tableBlock(headers: headers, rows: rows)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .environment(\.openURL, OpenURLAction { url in
            TerminalLauncher.openMarkdownLink(url, projectCwd: projectCwd)
                ? .handled
                : .discarded
        })
    }

    @ViewBuilder
    private func proseBlock(_ text: String) -> some View {
        let content = Text(Self.parseProse(text, projectCwd: projectCwd))
            .font(baseFont)
            .foregroundStyle(.primary)
            .multilineTextAlignment(.leading)
            .lineSpacing(4)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)

        if Self.containsLinks(text) {
            content.onContinuousHover { phase in
                switch phase {
                case .active: NSCursor.pointingHand.set()
                case .ended: NSCursor.arrow.set()
                }
            }
        } else {
            content
        }
    }

    private func codeBlock(language: String, body: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if !language.isEmpty {
                Text(language)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
            }
            // Monospaced + preserved newlines: ASCII trees / architecture diagrams.
            Text(body.isEmpty ? " " : body)
                .font(.system(size: 12, weight: .regular, design: .monospaced))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.leading)
                .lineSpacing(2)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color.secondary.opacity(0.10),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    /// GFM-style pipe table → real grid with header row + dividers.
    private func tableBlock(headers: [String], rows: [[String]]) -> some View {
        let columnCount = max(
            headers.count,
            rows.map(\.count).max() ?? 0,
            1
        )

        return VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack(alignment: .top, spacing: 0) {
                ForEach(0..<columnCount, id: \.self) { col in
                    let cell = col < headers.count ? headers[col] : ""
                    Text(Self.parseProse(cell, projectCwd: projectCwd))
                        .font(baseFont.weight(.semibold))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                    if col < columnCount - 1 {
                        Rectangle()
                            .fill(Color.primary.opacity(0.08))
                            .frame(width: 1)
                    }
                }
            }
            .background(Color.secondary.opacity(0.12))

            Rectangle()
                .fill(Color.primary.opacity(0.10))
                .frame(height: 1)

            ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, row in
                HStack(alignment: .top, spacing: 0) {
                    ForEach(0..<columnCount, id: \.self) { col in
                        let cell = col < row.count ? row[col] : ""
                        Text(Self.parseProse(cell, projectCwd: projectCwd))
                            .font(baseFont)
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.leading)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                        if col < columnCount - 1 {
                            Rectangle()
                                .fill(Color.primary.opacity(0.06))
                                .frame(width: 1)
                        }
                    }
                }
                .background(rowIndex.isMultiple(of: 2) ? Color.clear : Color.secondary.opacity(0.05))

                if rowIndex < rows.count - 1 {
                    Rectangle()
                        .fill(Color.primary.opacity(0.06))
                        .frame(height: 1)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
        )
    }

    // MARK: - Segmentation (prose vs fenced code vs tables)

    /// Split markdown into prose, fenced code, and GFM tables so ```text trees are not
    /// flattened by AttributedString's inline markdown parser and pipe tables render as grids.
    private static func segments(from raw: String) -> [Segment] {
        var unified = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        if unified.contains("\\n"), !unified.contains("\n") {
            unified = unified
                .replacingOccurrences(of: "\\n", with: "\n")
                .replacingOccurrences(of: "\\t", with: "\t")
        }

        var parts: [Segment] = []
        var proseLines: [String] = []
        var inFence = false
        var fenceLanguage = ""
        var fenceBody: [String] = []

        func flushProse() {
            let joined = proseLines.joined(separator: "\n")
            parts.append(contentsOf: splitProseAndTables(joined))
            proseLines = []
        }

        for line in unified.split(separator: "\n", omittingEmptySubsequences: false) {
            let rawLine = String(line)
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("```") {
                if inFence {
                    // Closing fence
                    let body = fenceBody.joined(separator: "\n")
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\n"))
                    parts.append(.code(language: fenceLanguage, body: body))
                    inFence = false
                    fenceLanguage = ""
                    fenceBody = []
                } else {
                    // Opening fence — flush any pending prose first.
                    flushProse()
                    inFence = true
                    fenceLanguage = String(trimmed.dropFirst(3))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    fenceBody = []
                }
                continue
            }

            if inFence {
                fenceBody.append(rawLine)
            } else {
                proseLines.append(rawLine)
            }
        }

        if inFence {
            // Unclosed fence: still show body as code so diagrams aren't lost.
            let body = fenceBody.joined(separator: "\n")
                .trimmingCharacters(in: CharacterSet(charactersIn: "\n"))
            parts.append(.code(language: fenceLanguage, body: body))
        } else {
            flushProse()
        }

        return parts
    }

    /// Within a prose chunk, peel out GFM pipe tables as separate segments.
    private static func splitProseAndTables(_ raw: String) -> [Segment] {
        let lines = raw
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        var result: [Segment] = []
        var proseBuf: [String] = []
        var index = 0

        func flushProseBuf() {
            let joined = proseBuf.joined(separator: "\n")
            let normalized = normalizeBlockMarkdown(joined)
            if !normalized.isEmpty {
                result.append(.prose(normalized))
            }
            proseBuf = []
        }

        while index < lines.count {
            // Header row + alignment/separator row starts a table.
            if index + 1 < lines.count,
               isTableRow(lines[index]),
               isTableSeparator(lines[index + 1])
            {
                flushProseBuf()
                let headers = parseTableCells(lines[index])
                index += 2
                var rows: [[String]] = []
                while index < lines.count {
                    let line = lines[index]
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    if trimmed.isEmpty { break }
                    if isTableSeparator(line) {
                        index += 1
                        continue
                    }
                    guard isTableRow(line) else { break }
                    rows.append(parseTableCells(line))
                    index += 1
                }
                result.append(.table(headers: headers, rows: rows))
                continue
            }

            proseBuf.append(lines[index])
            index += 1
        }

        flushProseBuf()
        return result
    }

    /// GFM table separator: `|---|---|` or `| :---: | --- |` (optional outer pipes).
    private static func isTableSeparator(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("-"), trimmed.contains("|") || trimmed.contains(":") else {
            return false
        }
        return trimmed.range(
            of: #"^\|?[\t ]*:?-{3,}:?[\t ]*(\|[\t ]*:?-{3,}:?[\t ]*)+\|?$"#,
            options: .regularExpression
        ) != nil
    }

    /// A table body/header row: at least one pipe with content on both sides
    /// (or leading/trailing pipe form `| a | b |`).
    private static func isTableRow(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.contains("|") else { return false }
        if isTableSeparator(trimmed) { return false }
        // Require a real cell boundary, not a lone pipe character in prose.
        let cells = parseTableCells(trimmed)
        return cells.count >= 2
    }

    private static func parseTableCells(_ line: String) -> [String] {
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("|") {
            trimmed = String(trimmed.dropFirst())
        }
        if trimmed.hasSuffix("|") {
            trimmed = String(trimmed.dropLast())
        }
        return trimmed
            .split(separator: "|", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func containsLinks(_ text: String) -> Bool {
        text.range(
            of: #"\[[^\]]+\]\([^)]+\)|<(?:https?|file):[^>]+>"#,
            options: .regularExpression
        ) != nil
    }

    static func parseProse(_ raw: String, projectCwd: String? = nil) -> AttributedString {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return AttributedString("") }

        var options = AttributedString.MarkdownParsingOptions()
        options.interpretedSyntax = .inlineOnlyPreservingWhitespace
        options.failurePolicy = .returnPartiallyParsedIfPossible

        let baseURL: URL? = {
            guard let cwd = projectCwd?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !cwd.isEmpty
            else { return nil }
            return URL(fileURLWithPath: cwd, isDirectory: true)
        }()

        if let parsed = try? AttributedString(
            markdown: text,
            options: options,
            baseURL: baseURL
        ) {
            return parsed
        }
        return AttributedString(text)
    }

    /// Turn common block markdown into plain multi-line text that still carries
    /// inline markers (`**bold**`, `` `code` ``). Preserves paragraph breaks.
    /// Call only on prose segments (fences already extracted).
    static func normalizeBlockMarkdown(_ raw: String) -> String {
        var unified = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        if unified.contains("\\n"), !unified.contains("\n") {
            unified = unified
                .replacingOccurrences(of: "\\n", with: "\n")
                .replacingOccurrences(of: "\\t", with: "\t")
        }

        var lines: [String] = []

        for line in unified.split(separator: "\n", omittingEmptySubsequences: false) {
            let rawLine = String(line)
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)

            // ATX headings → bold line (inline markdown still applies).
            if trimmed.range(of: #"^#{1,6}[ \t]+\S"#, options: .regularExpression) != nil {
                let body = trimmed.replacingOccurrences(
                    of: #"^#{1,6}[ \t]+"#,
                    with: "",
                    options: .regularExpression
                )
                lines.append(body.isEmpty ? "" : "**\(body)**")
                continue
            }

            // Unordered list → bullet, preserving indent for nesting.
            if let bullet = matchGroups(rawLine, pattern: #"^([ \t]*)[-*+][ \t]+(.*)$"#),
               bullet.count == 2
            {
                lines.append("\(bullet[0])• \(bullet[1])")
                continue
            }

            // Ordered list → keep number, normalize spacing.
            if let ordered = matchGroups(rawLine, pattern: #"^([ \t]*)(\d+)\.[ \t]+(.*)$"#),
               ordered.count == 3
            {
                lines.append("\(ordered[0])\(ordered[1]). \(ordered[2])")
                continue
            }

            lines.append(rawLine)
        }

        while lines.first?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            lines.removeFirst()
        }
        while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            lines.removeLast()
        }
        return lines.joined(separator: "\n")
    }

    /// Capture groups 1…n for a full-line regex match.
    private static func matchGroups(_ line: String, pattern: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = line as NSString
        guard let result = re.firstMatch(
            in: line,
            range: NSRange(location: 0, length: ns.length)
        ),
              result.numberOfRanges >= 2
        else { return nil }
        return (1..<result.numberOfRanges).map { ns.substring(with: result.range(at: $0)) }
    }
}

// MARK: - Collapsible message (≤20% collapsed, ≤45% expanded)

/// User message / outcome on the **right detail panel**.
/// - Short messages: full text, no chevron / fade.
/// - Long messages: preview capped to ~20% panel height + roll-down chevron.
/// - Expanded: still capped (~45% panel) with internal scroll + roll-up chevron,
///   so multi-hundred-line blobs never dominate the inspector.
private struct CollapsibleMessageCard: View {
    let sectionTitle: String
    let message: String
    let panelHeight: CGFloat
    var projectCwd: String? = nil
    @Binding var expanded: Bool

    private let chevronRowHeight: CGFloat = 40

    /// Measured full content height (title + body + padding).
    @State private var contentHeight: CGFloat = 0

    private var lineCount: Int {
        max(1, message.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count)
    }

    private var panel: CGFloat {
        panelHeight > 1 ? panelHeight : 640
    }

    /// Total card budget when collapsed (preview + chevron) ≈ 20% of panel.
    private var collapsedTotalMax: CGFloat {
        max(120, panel * 0.20)
    }

    /// Clipped preview area only — chevron sits below, never cut off.
    private var collapsedPreviewMax: CGFloat {
        max(72, collapsedTotalMax - chevronRowHeight)
    }

    /// Even when expanded, never grow past ~45% of the detail panel.
    private var expandedBodyMax: CGFloat {
        max(200, panel * 0.45)
    }

    /// Use the rendered height once SwiftUI has measured it. Text length only
    /// supplies an initial guess during the first layout pass.
    private var overflows: Bool {
        if contentHeight > 0 {
            return contentHeight > collapsedPreviewMax + 1
        }

        let count = message.count

        // Clearly short — never show collapse chrome (avoids shadow on full text).
        if count <= 140 && lineCount <= 3 { return false }
        if count <= 200 && lineCount <= 2 { return false }

        // Initial guess before the rendered height arrives.
        if count > 240 || lineCount > 5 { return true }
        return count > 160 || lineCount > 3
    }

    /// Expanded content that still exceeds the expanded cap needs in-card scroll.
    private var needsExpandedScroll: Bool {
        if contentHeight > 0 {
            return contentHeight > expandedBodyMax + 8
        }
        // Heuristic before measure: many lines or lots of characters.
        return lineCount > 18 || message.count > 1_200
    }

    private var isCollapsed: Bool {
        overflows && !expanded
    }

    var body: some View {
        VStack(spacing: 0) {
            bodyRegion

            if overflows {
                Button {
                    withAnimation(.spring(response: 0.36, dampingFraction: 0.88)) {
                        expanded.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 12, weight: .semibold))
                        Text(expanded ? "Roll up" : "Roll down")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        Capsule()
                            .fill(Color(nsColor: .controlBackgroundColor))
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(expanded ? "Collapse to a short preview" : "Expand (still height-limited)")
                .frame(maxWidth: .infinity)
                .frame(height: chevronRowHeight)
                .accessibilityLabel(expanded ? "Roll up message" : "Roll down message")
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(color: .black.opacity(0.04), radius: 2, y: 1)
        .onPreferenceChange(MessageContentHeightKey.self) { height in
            guard height > 0 else { return }
            Task { @MainActor in
                if abs(height - contentHeight) > 0.5 {
                    contentHeight = height
                }
            }
        }
        .onChange(of: message) { _, _ in
            contentHeight = 0
            expanded = false
        }
    }

    @ViewBuilder
    private var bodyRegion: some View {
        if isCollapsed {
            // Preview: clip + fade; no scroll (roll down to read more).
            ZStack(alignment: .bottom) {
                measuredContent
                    .frame(maxWidth: .infinity, alignment: .topLeading)

                LinearGradient(
                    colors: [
                        Color(nsColor: .controlBackgroundColor).opacity(0),
                        Color(nsColor: .controlBackgroundColor).opacity(0.75),
                        Color(nsColor: .controlBackgroundColor),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 36)
                .allowsHitTesting(false)
            }
            .frame(maxHeight: collapsedPreviewMax, alignment: .top)
            .clipped()
        } else if overflows, needsExpandedScroll {
            // Expanded but still long: fixed max height + scroll.
            // Use a fixed height so macOS ScrollView cannot grow with content.
            ScrollView {
                measuredContent
            }
            .frame(height: expandedBodyMax)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        } else {
            // Short content, or expanded content that fits under the expanded cap.
            measuredContent
                .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    /// Full message layout used for display and for height measurement.
    private var measuredContent: some View {
        messageContent
            .background(
                GeometryReader { geo in
                    Color.clear.preference(
                        key: MessageContentHeightKey.self,
                        value: geo.size.height
                    )
                }
            )
    }

    private var messageContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(sectionTitle)
                .font(.headline)
                .foregroundStyle(.secondary)

            MarkdownText(message, baseFont: .body, projectCwd: projectCwd)
                .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .padding(.horizontal, 18)
        .padding(.top, 18)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}

private struct MessageContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

// MARK: - Detail presentation helpers

private enum NodeDetailStyle {
    /// Full message body for the inspector — not the short map/AI station title.
    static func primaryMessage(for node: GraphNode) -> String {
        let raw = node.title
            .replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Cluster collapse labels are noise; prefer summary when present.
        if node.kind == "cluster" {
            let lower = raw.lowercased()
            if lower.hasPrefix("…+")
                || lower.hasPrefix("...+")
                || lower.contains("more clusters")
                || lower.contains("more work groups")
            {
                if let summary = node.summaryText?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !summary.isEmpty
                {
                    return summary
                }
            }
        }
        return raw
    }

    static func messageSectionTitle(for node: GraphNode) -> String {
        switch node.kind {
        case "goal", "turn": return "User message"
        case "command": return "Command"
        case "cluster": return "Collapsed work"
        case "subagent": return "Subagent"
        default: return "Details"
        }
    }

    /// Map/outline titles often include a kind prefix (`Goal · …`); the chip already
    /// shows kind, so strip it for the inspector header.
    static func inspectorTitle(from mapTitle: String) -> String {
        var t = mapTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        t = t.replacingOccurrences(
            of: #"^(Goal|Turn|Subagent|Plan step)\s*[·•\-:]+\s*"#,
            with: "",
            options: .regularExpression
        )
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Compact structural line for contained-work rows: `Turn · 13 tools · Failed`.
    static func structuralLabel(for node: GraphNode) -> String {
        var parts: [String] = [kindLabel(for: node)]
        if node.toolCalls > 0 {
            parts.append("\(node.toolCalls) tool\(node.toolCalls == 1 ? "" : "s")")
        }
        parts.append(statusLabel(node.status))
        return parts.joined(separator: " · ")
    }

    static func kindLabel(for node: GraphNode) -> String {
        switch node.kind {
        case "goal": return "Goal"
        case "turn": return "Turn"
        case "plan_step": return "Plan step"
        case "explore": return "Explore"
        case "edit": return "Edit"
        case "verify": return "Verify"
        case "command": return "Command"
        case "subagent": return "Subagent"
        case "compact": return "Compaction"
        case "cluster": return "Work cluster"
        case "failed": return "Failed"
        default: return node.kind.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    static func statusLabel(_ status: String) -> String {
        switch status {
        case "done", "ok": return "Done"
        case "failed": return "Failed"
        case "active": return "Active"
        case "aborted": return "Aborted"
        case "unknown", "": return "Unknown"
        default: return status.capitalized
        }
    }

    static func statusColor(_ status: String) -> Color {
        switch status {
        case "failed": return .red
        case "done", "ok": return .green
        case "active": return .orange
        case "aborted": return .yellow
        default: return .secondary
        }
    }

    static func color(for node: GraphNode) -> Color {
        if node.status == "failed" { return .red }
        switch node.kind {
        case "goal": return .accentColor
        case "edit": return .orange
        case "verify": return .green
        case "subagent": return .purple
        case "explore": return .blue
        case "command": return .teal
        case "cluster": return .indigo
        case "compact": return .gray
        case "turn": return .secondary
        default: return .secondary
        }
    }
}
