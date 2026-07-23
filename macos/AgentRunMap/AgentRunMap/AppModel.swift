import AppKit
import Foundation
import SwiftUI

@MainActor
final class AppModel: ObservableObject {
    @Published var sessions: [SessionSummary] = []
    /// path → one-line list label (duplicate titles get Codex-style ` (2)`, ` (3)`, …)
    @Published var sessionListLabels: [String: String] = [:]
    @Published var isLoadingList = false
    @Published var listError: String?
    @Published private(set) var isLoadingMoreSessions = false
    @Published private(set) var canLoadMoreSessions = false
    @Published private(set) var loadMoreSessionsError: String?

    @Published var selectedSession: SessionSummary?
    @Published var graph: RunGraphPayload?
    @Published var isLoadingGraph = false
    @Published var graphError: String?
    @Published var useFullTurns = false

    /// Path of the graph currently shown (for window title / refresh).
    @Published var openRolloutPath: String?

    /// Live-tail state for the open rollout. Monitoring remains active after a
    /// turn completes so a resumed turn can become live without reopening it.
    @Published private(set) var isLiveSession = false
    @Published private(set) var isLiveRefreshing = false
    @Published private(set) var lastLiveRefreshAt: Date?
    @Published private(set) var liveTailError: String?

    /// AI-enhanced titles for the open session (node id → title).
    @Published var aiTitles: [String: String] = [:]
    @Published var aiTitlesModel: String?
    @Published var isEnhancingTitles = false
    @Published var enhanceError: String?
    @Published var hasAITitles = false

    /// Brief status after Copy Markdown (e.g. "Copied · 12 KB"); cleared automatically.
    @Published var markdownCopyStatus: String?
    @Published var markdownCopyError: String?

    /// Agency layer: resume / fork / handoff status.
    @Published var agencyStatus: String?
    @Published var agencyError: String?
    @Published var isForkingFromHere = false

    // MARK: Tier 1 map modes

    /// Dim stations not on a failure/recovery path.
    @Published var highlightFailures = false
    /// Space the metro spine by elapsed time (not only topology).
    @Published var timeScaledLayout = true

    /// Parent sessions when drilling into a subagent child rollout.
    @Published var sessionNavStack: [SessionNavFrame] = []
    @Published var childOpenError: String?

    /// Disk filmstrip selection (touch id from `DiskIndex.touches`).
    @Published var selectedDiskTouchId: String?

    private let runner = GraphScriptRunner()
    private let titleEnhancer = OpenAITitleEnhancer()
    private var graphLoadRequestID: UUID?
    private var titleEnhancementRequestID: UUID?
    private var liveTailTask: Task<Void, Never>?
    private var sessionListMonitorTask: Task<Void, Never>?
    private var monitoredRolloutPath: String?
    private var sessionListLimit = AppModel.initialSessionListLimit
    private var hasLoadedFullSessionIndex = false

    private static let initialSessionListLimit = 30
    private static let sessionListPageSize = 50

    /// True while any session-index request owns the shared list state.
    var isSessionListBusy: Bool {
        isLoadingList || isLoadingMoreSessions
    }

    private struct RolloutFingerprint: Equatable {
        let size: UInt64
        let modificationTime: TimeInterval
    }

    var scriptPathDescription: String {
        if let url = runner.resolveScriptPath() {
            return url.path
        }
        return "(script not found)"
    }

    /// Node IDs that stay bright when `highlightFailures` is on (empty = no failures).
    var failureHighlightIDs: Set<String> {
        guard let graph else { return [] }
        return FailurePath.highlightedIDs(in: graph)
    }

    /// Disk filmstrip index for the open graph (JSON `disk` or rebuilt from nodes).
    var diskIndex: DiskIndex {
        guard let graph else {
            return DiskIndex()
        }
        if let disk = graph.disk, !disk.isEmpty {
            return disk
        }
        return DiskIndex.rebuilt(from: graph.nodes)
    }

    /// Select a filmstrip touch and focus its graph station.
    func selectDiskTouch(_ touch: DiskTouch) {
        selectedDiskTouchId = touch.id
    }

    /// Touches that belong to a station (and its reachable children when useful).
    func diskTouches(forNodeId nodeId: String, includeDescendants: Bool = true) -> [DiskTouch] {
        let index = diskIndex
        guard includeDescendants, let graph else {
            return index.touches.filter { $0.nodeId == nodeId }
        }
        var ids: Set<String> = [nodeId]
        if includeDescendants {
            ids.formUnion(reachableNodeIDs(from: [nodeId], in: graph))
        }
        return index.touches.filter { ids.contains($0.nodeId) }
    }

    private func reachableNodeIDs(from roots: [String], in graph: RunGraphPayload) -> Set<String> {
        let byId = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        var seen = Set<String>()
        var stack = roots
        while let id = stack.popLast() {
            guard seen.insert(id).inserted, let node = byId[id] else { continue }
            stack.append(contentsOf: node.children)
        }
        return seen
    }

    func refreshSessions() async {
        guard !isSessionListBusy else { return }
        isLoadingList = true
        listError = nil
        loadMoreSessionsError = nil
        defer { isLoadingList = false }
        do {
            try await replaceSessionList(limit: sessionListLimit)
        } catch {
            if sessions.isEmpty {
                listError = error.localizedDescription
                sessionListLabels = [:]
                canLoadMoreSessions = false
            } else {
                loadMoreSessionsError = "Refresh failed: \(error.localizedDescription)"
            }
        }
    }

    /// Keep recent task rows and their live state current while either app view
    /// is open. Both views call this; the guard keeps one shared poller.
    func startSessionListMonitoring() {
        guard sessionListMonitorTask == nil else { return }
        sessionListMonitorTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                } catch {
                    return
                }
                guard let self else { return }
                await self.refreshRecentSessionActivity()
            }
        }
    }

    /// The graph payload is the freshest source for the open task. List state
    /// covers every other task without requiring it to be opened first.
    func isSessionLive(_ session: SessionSummary) -> Bool {
        session.inProgress || (openRolloutPath == session.path && isLiveSession)
    }

    private func refreshRecentSessionActivity() async {
        guard !isSessionListBusy else { return }
        let recent: [SessionSummary]
        do {
            let limit = hasLoadedFullSessionIndex
                ? Self.initialSessionListLimit + 1
                : sessionListLimit + 1
            recent = try await runner.listSessions(limit: limit)
        } catch {
            // A background poll must not replace a good list with an error.
            return
        }

        let displayedRecentCount = min(Self.initialSessionListLimit, sessions.count)
        let displayedRecentPaths = Set(sessions.prefix(displayedRecentCount).map(\.path))
        let fetchedRecent = Array(recent.prefix(Self.initialSessionListLimit))
        let fetchedRecentPaths = Set(fetchedRecent.map(\.path))

        if sessions.isEmpty || displayedRecentPaths != fetchedRecentPaths {
            if hasLoadedFullSessionIndex {
                var byPath = Dictionary(uniqueKeysWithValues: sessions.map { ($0.path, $0) })
                for session in fetchedRecent {
                    byPath[session.path] = session
                }
                sessions = byPath.values.sorted { $0.mtime > $1.mtime }
                sessionListLabels = SessionListLabeler.labels(for: sessions)
            } else {
                sessions = Array(recent.prefix(sessionListLimit))
                canLoadMoreSessions = recent.count > sessionListLimit
                sessionListLabels = SessionListLabeler.labels(for: sessions)
            }
        } else {
            // Preserve row order while a live task appends several times a second.
            let updates = Dictionary(uniqueKeysWithValues: fetchedRecent.map { ($0.path, $0) })
            sessions = sessions.map { updates[$0.path] ?? $0 }
        }

        if let selectedPath = selectedSession?.path {
            selectedSession = sessions.first(where: { $0.path == selectedPath })
        }
    }

    /// Expand the recent-session window while keeping the list sorted by the parser.
    func loadMoreSessions() async {
        guard canLoadMoreSessions, !isLoadingMoreSessions, !isLoadingList else { return }
        isLoadingMoreSessions = true
        loadMoreSessionsError = nil
        defer { isLoadingMoreSessions = false }

        let nextLimit = sessionListLimit + Self.sessionListPageSize
        do {
            try await replaceSessionList(limit: nextLimit)
            sessionListLimit = nextLimit
        } catch {
            loadMoreSessionsError = error.localizedDescription
        }
    }

    /// Load the full index before applying a project filter so older matches are included.
    func loadAllSessionsForFiltering() async {
        guard canLoadMoreSessions, !isLoadingMoreSessions, !isLoadingList else { return }
        isLoadingMoreSessions = true
        loadMoreSessionsError = nil
        defer { isLoadingMoreSessions = false }

        do {
            let fetched = try await runner.listSessions(limit: 0)
            sessions = fetched
            canLoadMoreSessions = false
            sessionListLimit = max(Self.initialSessionListLimit, fetched.count)
            hasLoadedFullSessionIndex = true
            sessionListLabels = SessionListLabeler.labels(for: sessions)
        } catch {
            loadMoreSessionsError = error.localizedDescription
        }
    }

    private func replaceSessionList(limit: Int) async throws {
        // Ask for one extra row so the UI knows whether another page exists.
        let fetched = try await runner.listSessions(limit: limit + 1)
        sessions = Array(fetched.prefix(limit))
        canLoadMoreSessions = fetched.count > limit
        hasLoadedFullSessionIndex = false
        sessionListLabels = SessionListLabeler.labels(for: sessions)
    }

    /// One-line label for the sessions sidebar / popover.
    func listLabel(for session: SessionSummary) -> String {
        sessionListLabels[session.path] ?? session.listBaseTitle
    }

    func openSession(_ session: SessionSummary) async {
        let isCrossSession = openRolloutPath != session.path
        if isCrossSession {
            clearGraphForSessionChange()
        }
        sessionNavStack = []
        childOpenError = nil
        selectedSession = session
        openRolloutPath = session.path
        await loadGraph(path: session.path)
    }

    /// Remove controls and live state tied to the prior session before the new
    /// path is selected. Same-session reloads keep their last good graph.
    private func clearGraphForSessionChange() {
        liveTailTask?.cancel()
        liveTailTask = nil
        monitoredRolloutPath = nil
        graph = nil
        graphError = nil
        isLiveSession = false
        isLiveRefreshing = false
        lastLiveRefreshAt = nil
        liveTailError = nil
        selectedDiskTouchId = nil
        aiTitles = [:]
        aiTitlesModel = nil
        hasAITitles = false
    }

    @discardableResult
    func loadGraph(path: String, preserveCurrentOnFailure: Bool = false) async -> GraphLoadResult {
        titleEnhancementRequestID = UUID()
        isEnhancingTitles = false
        await titleEnhancer.cancelCurrentRequest()
        let requestID = UUID()
        graphLoadRequestID = requestID
        let full = useFullTurns
        let fingerprintBeforeLoad = Self.rolloutFingerprint(path: path)
        isLoadingGraph = true
        graphError = nil
        enhanceError = nil
        childOpenError = nil
        markdownCopyStatus = nil
        markdownCopyError = nil
        agencyError = nil
        agencyStatus = nil
        defer {
            if graphLoadRequestID == requestID {
                isLoadingGraph = false
            }
        }
        do {
            let loaded = try await runner.loadGraph(rolloutPath: path, full: full)
            guard graphLoadRequestID == requestID else { return .superseded }
            graph = loaded
            openRolloutPath = path
            selectedDiskTouchId = nil
            isLiveSession = loaded.session.inProgress ?? false
            startLiveTail(path: path, baseline: fingerprintBeforeLoad)
            if let match = sessions.first(where: { $0.path == path }) {
                selectedSession = match
            }
            loadCachedTitles(for: loaded.session.sessionId)
            return .loaded
        } catch {
            guard graphLoadRequestID == requestID else { return .superseded }
            if !preserveCurrentOnFailure {
                graph = nil
                aiTitles = [:]
                hasAITitles = false
                aiTitlesModel = nil
            }
            graphError = error.localizedDescription
            return .failed
        }
    }

    /// Current spine station for a live run.
    var currentWorkNodeID: String? {
        guard let graph else { return nil }
        let nodesByID = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        if let active = graph.spine.reversed().first(where: {
            nodesByID[$0]?.status == "active"
        }) {
            return active
        }
        return graph.spine.last(where: { nodesByID[$0]?.kind != "goal" })
    }

    /// Preferred node to select when a graph first loads.
    var defaultSelectedNodeID: String? {
        guard let graph else { return nil }
        if isLiveSession, let currentWorkNodeID {
            return currentWorkNodeID
        }
        if let goal = graph.nodes.first(where: { $0.kind == "goal" || $0.id == "goal" }) {
            return goal.id
        }
        return graph.spine.first
    }

    func reloadCurrentGraph() async {
        guard let path = openRolloutPath else { return }
        await loadGraph(path: path)
    }

    // MARK: - Live rollout tail

    /// Poll the open JSONL's cheap filesystem metadata and only re-run the parser
    /// after an append/rewrite. This avoids continuously parsing idle sessions.
    private func startLiveTail(path: String, baseline: RolloutFingerprint?) {
        guard monitoredRolloutPath != path else { return }

        liveTailTask?.cancel()
        monitoredRolloutPath = path
        liveTailError = nil

        liveTailTask = Task { [weak self] in
            var observed = baseline
            var lastRefresh = Date.distantPast
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 750_000_000)
                } catch {
                    return
                }

                guard let self, self.monitoredRolloutPath == path else { return }
                guard let current = Self.rolloutFingerprint(path: path) else {
                    self.liveTailError = "The open rollout is no longer available."
                    continue
                }
                guard current != observed else { continue }
                // Active rollouts can append many times per second. Coalesce
                // changes so the deterministic parser runs at most every 2s.
                guard Date().timeIntervalSince(lastRefresh) >= 2 else { continue }
                observed = current
                lastRefresh = Date()
                await self.refreshGraphFromTail(path: path)
            }
        }
    }

    /// Refresh without replacing the map with a loading spinner. A transient
    /// parse error leaves the last good graph visible and is retried on append.
    private func refreshGraphFromTail(path: String) async {
        guard openRolloutPath == path, !isLiveRefreshing else { return }
        titleEnhancementRequestID = UUID()
        isEnhancingTitles = false
        await titleEnhancer.cancelCurrentRequest()
        let full = useFullTurns
        isLiveRefreshing = true
        defer { isLiveRefreshing = false }

        do {
            let loaded = try await runner.loadGraph(rolloutPath: path, full: full)
            guard openRolloutPath == path, useFullTurns == full else { return }
            graph = loaded
            isLiveSession = loaded.session.inProgress ?? false
            lastLiveRefreshAt = Date()
            liveTailError = nil
        } catch {
            guard openRolloutPath == path else { return }
            liveTailError = "Live refresh delayed: \(error.localizedDescription)"
        }
    }

    private static func rolloutFingerprint(path: String) -> RolloutFingerprint? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attributes[.size] as? NSNumber,
              let modified = attributes[.modificationDate] as? Date
        else { return nil }
        return RolloutFingerprint(
            size: size.uint64Value,
            modificationTime: modified.timeIntervalSince1970
        )
    }

    // MARK: - Subagent session jump

    /// Open a child agent rollout by session UUID (from `child_session_id`).
    func openChildSession(id childId: String, fromNodeTitle: String?) async {
        childOpenError = nil
        if sessions.isEmpty {
            await refreshSessions()
        }
        func matchingSession(in candidates: [SessionSummary]) -> SessionSummary? {
            candidates.first(where: {
                ($0.sessionId ?? "").caseInsensitiveCompare(childId) == .orderedSame
                    || $0.path.localizedCaseInsensitiveContains(childId)
            })
        }
        var match = matchingSession(in: sessions)
        if match == nil, let allSessions = try? await runner.listSessions(limit: 0) {
            match = matchingSession(in: allSessions)
        }
        guard let match else {
            childOpenError = "Could not find child session \(childId.prefix(8))… in ~/.codex/sessions. It may be archived or pruned."
            return
        }

        let parentFrame = openRolloutPath.flatMap { path in
            graph.map {
                SessionNavFrame(
                    path: path,
                    sessionId: $0.session.sessionId,
                    title: $0.session.title ?? fromNodeTitle ?? listLabel(for: selectedSession ?? match),
                    summary: selectedSession
                )
            }
        }

        let result = await loadGraph(path: match.path, preserveCurrentOnFailure: true)
        switch result {
        case .loaded:
            selectedSession = match
            if let parentFrame {
                sessionNavStack.append(parentFrame)
            }
        case .failed:
            childOpenError = graphError ?? "Could not open child session."
            graphError = nil
        case .superseded:
            break
        }
    }

    /// Pop back to the parent session after a subagent drill.
    func popSessionNavigation() async {
        guard let frame = sessionNavStack.last else { return }
        childOpenError = nil
        let result = await loadGraph(path: frame.path, preserveCurrentOnFailure: true)
        switch result {
        case .loaded:
            selectedSession = frame.summary
                ?? sessions.first(where: { $0.path == frame.path })
            sessionNavStack.removeLast()
        case .failed:
            childOpenError = graphError ?? "Could not return to parent session."
            graphError = nil
        case .superseded:
            break
        }
    }

    // MARK: - Display titles

    /// Prefer a better title when present; otherwise use the heuristic shortener.
    func displayTitle(for node: GraphNode) -> String {
        if let ai = aiTitles[node.id], !ai.isEmpty {
            return ai
        }
        let role: StationTitle.Role
        switch node.kind {
        case "goal": role = .goal
        case "subagent": role = .subagent
        default: role = .generic
        }
        return StationTitle.shorten(node, role: role)
    }

    // MARK: - Markdown handoff (clipboard)

    /// Build an agent-oriented Markdown dump of the open map and copy it to the pasteboard.
    @discardableResult
    func copyMapMarkdownToClipboard() -> Bool {
        markdownCopyError = nil
        markdownCopyStatus = nil
        guard let graph else {
            markdownCopyError = "Load a session first."
            return false
        }

        let markdown = RunGraphMarkdown.export(
            graph: graph,
            titleFor: { [weak self] node in
                self?.displayTitle(for: node) ?? node.title
            }
        )

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let ok = pasteboard.setString(markdown, forType: .string)
        guard ok else {
            markdownCopyError = "Could not write to the clipboard."
            return false
        }

        let bytes = markdown.utf8.count
        let sizeLabel: String
        if bytes < 1024 {
            sizeLabel = "\(bytes) B"
        } else {
            sizeLabel = String(format: "%.1f KB", Double(bytes) / 1024.0)
        }
        markdownCopyStatus = "Copied Markdown · \(sizeLabel)"

        // Auto-clear the success chip after a moment.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            if self.markdownCopyStatus?.hasPrefix("Copied") == true {
                self.markdownCopyStatus = nil
            }
        }
        return true
    }

    // MARK: - Agency (launch Codex from the map)

    enum AgencyAction: String {
        case resume
        case fork
    }

    /// Where resume/fork should point for a selected station (or whole session).
    struct LaunchTarget: Sendable {
        let sessionId: String
        let cwd: String?
        let turnId: String?
        let rolloutPath: String?
        let label: String
        /// True when targeting a child subagent session rather than the open parent.
        let isSubagentTarget: Bool
    }

    /// Resolve session id / cwd / turn for launching Codex.
    func resolveLaunchTarget(for node: GraphNode?) -> LaunchTarget? {
        guard let graph else { return nil }

        // Purple subagent station → child session (whole-session resume/fork only).
        if let node,
           node.kind == "subagent",
           let childId = node.childSessionId,
           !childId.isEmpty
        {
            let childSession = sessions.first {
                ($0.sessionId ?? "").caseInsensitiveCompare(childId) == .orderedSame
            }
            return LaunchTarget(
                sessionId: childId,
                cwd: childSession?.cwd ?? graph.session.cwd,
                turnId: nil,
                rolloutPath: childSession?.path,
                label: displayTitle(for: node),
                isSubagentTarget: true
            )
        }

        let turnId = node.flatMap { resolvedTurnId(for: $0) }
        return LaunchTarget(
            sessionId: graph.session.sessionId,
            cwd: graph.session.cwd,
            turnId: turnId,
            rolloutPath: graph.session.rolloutPath,
            label: node.map { displayTitle(for: $0) } ?? (graph.session.title ?? "session"),
            isSubagentTarget: false
        )
    }

    /// Codex turn UUID for mid-run fork: own `turnId` or nearest ancestor on the spine.
    func resolvedTurnId(for node: GraphNode) -> String? {
        if let t = node.turnId, !t.isEmpty { return t }
        guard let graph else { return nil }
        var parentOf: [String: String] = [:]
        for n in graph.nodes {
            for child in n.children {
                parentOf[child] = n.id
            }
        }
        let byId = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        var current: String? = parentOf[node.id]
        var guardCount = 0
        while let id = current, guardCount < 32 {
            if let parent = byId[id] {
                if let t = parent.turnId, !t.isEmpty { return t }
            }
            current = parentOf[id]
            guardCount += 1
        }
        return nil
    }

    @discardableResult
    func resumeInTerminal(node: GraphNode? = nil) -> Bool {
        launchSessionVerb(.resume, node: node)
    }

    @discardableResult
    func forkInTerminal(node: GraphNode? = nil) -> Bool {
        launchSessionVerb(.fork, node: node)
    }

    /// Mid-run fork: app-server `thread/fork` + `lastTurnId`, with soft fallback.
    func forkFromHere(node: GraphNode) async {
        guard !isForkingFromHere else { return }
        agencyError = nil
        agencyStatus = nil
        guard let target = resolveLaunchTarget(for: node) else {
            agencyError = "Load a session first."
            return
        }
        // Subagent stations: whole-session fork of the child (no mid-run id).
        if target.isSubagentTarget {
            _ = forkInTerminal(node: node)
            return
        }

        let turnId = target.turnId
        isForkingFromHere = true
        defer { isForkingFromHere = false }

        if let turnId, !turnId.isEmpty {
            do {
                guard let codexPath = resolvedCodexPathForLaunch() else { return }
                let client = CodexAppServerClient(codexPath: codexPath)
                let result = try await client.forkThroughTurn(
                    threadId: target.sessionId,
                    lastTurnId: turnId,
                    cwd: target.cwd
                )
                let cmd = TerminalLauncher.codexSessionCommand(
                    verb: "resume",
                    sessionId: result.newThreadId,
                    cwd: target.cwd,
                    codexPath: codexPath
                )
                try TerminalLauncher.openTerminal(running: cmd)
                setAgencyStatus(
                    "Forked from turn · resumed \(result.newThreadId.prefix(8))… in Terminal"
                )
                return
            } catch {
                if error is CancellationError { return }
                // Soft-fail: continue with full fork + station handoff.
                agencyError =
                    "Mid-run fork via app-server failed (\(error.localizedDescription)). "
                    + "Falling back to full session fork + station handoff."
            }
        }

        // Fallback: copy scoped handoff, then full-session fork with a continue prompt.
        _ = copyStationHandoff(node: node, quiet: true)
        let prompt =
            "Continue from the station described in the clipboard handoff "
            + "(node \(node.id)"
            + (turnId.map { ", turn \($0)" } ?? "")
            + "). Prefer that point in the run; working tree may already include later edits."
        guard let codexPath = resolvedCodexPathForLaunch() else { return }
        let cmd = TerminalLauncher.codexSessionCommand(
            verb: "fork",
            sessionId: target.sessionId,
            cwd: target.cwd,
            prompt: prompt,
            codexPath: codexPath
        )
        do {
            try TerminalLauncher.openTerminal(running: cmd)
            setAgencyStatus(
                turnId == nil
                    ? "Forked session in Terminal · station handoff on clipboard (no turn id)"
                    : "Forked full session in Terminal · station handoff on clipboard"
            )
        } catch {
            agencyError = error.localizedDescription
        }
    }

    @discardableResult
    func copyLaunchCommand(_ action: AgencyAction, node: GraphNode? = nil) -> Bool {
        agencyError = nil
        guard let target = resolveLaunchTarget(for: node) else {
            agencyError = "Load a session first."
            return false
        }
        let verb = action == .resume ? "resume" : "fork"
        let cmd = TerminalLauncher.codexSessionCommand(
            verb: verb,
            sessionId: target.sessionId,
            cwd: target.cwd
        )
        guard TerminalLauncher.copyToPasteboard(cmd) else {
            agencyError = "Could not write to the clipboard."
            return false
        }
        setAgencyStatus("Copied `codex \(verb)` command")
        return true
    }

    @discardableResult
    func copyStationHandoff(node: GraphNode, quiet: Bool = false) -> Bool {
        agencyError = nil
        if !quiet {
            markdownCopyError = nil
            markdownCopyStatus = nil
        }
        guard let graph else {
            agencyError = "Load a session first."
            return false
        }
        let markdown = RunGraphMarkdown.export(
            graph: graph,
            titleFor: { [weak self] n in
                self?.displayTitle(for: n) ?? n.title
            },
            throughNodeId: node.id,
            focusNodeId: node.id
        )
        guard TerminalLauncher.copyToPasteboard(markdown) else {
            agencyError = "Could not write to the clipboard."
            return false
        }
        if !quiet {
            let bytes = markdown.utf8.count
            let sizeLabel = bytes < 1024
                ? "\(bytes) B"
                : String(format: "%.1f KB", Double(bytes) / 1024.0)
            setAgencyStatus("Copied station handoff · \(sizeLabel)")
            markdownCopyStatus = "Copied station handoff · \(sizeLabel)"
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 3_500_000_000)
                if self.markdownCopyStatus?.hasPrefix("Copied") == true {
                    self.markdownCopyStatus = nil
                }
            }
        }
        return true
    }

    @discardableResult
    func revealRolloutInFinder() -> Bool {
        agencyError = nil
        let path = graph?.session.rolloutPath ?? openRolloutPath
        guard let path, !path.isEmpty else {
            agencyError = "No rollout path for this session."
            return false
        }
        do {
            try TerminalLauncher.revealInFinder(path: path)
            setAgencyStatus("Revealed rollout in Finder")
            return true
        } catch {
            agencyError = error.localizedDescription
            return false
        }
    }

    /// Session-list convenience (no open graph required if summary has id + path).
    func resumeSessionSummary(_ session: SessionSummary) {
        agencyError = nil
        guard let id = session.sessionId, !id.isEmpty else {
            agencyError = "Session has no id."
            return
        }
        guard let codexPath = resolvedCodexPathForLaunch() else { return }
        let cmd = TerminalLauncher.codexSessionCommand(
            verb: "resume",
            sessionId: id,
            cwd: session.cwd,
            codexPath: codexPath
        )
        do {
            try TerminalLauncher.openTerminal(running: cmd)
            setAgencyStatus("Opened `codex resume` in Terminal")
        } catch {
            agencyError = error.localizedDescription
        }
    }

    func forkSessionSummary(_ session: SessionSummary) {
        agencyError = nil
        guard let id = session.sessionId, !id.isEmpty else {
            agencyError = "Session has no id."
            return
        }
        guard let codexPath = resolvedCodexPathForLaunch() else { return }
        let cmd = TerminalLauncher.codexSessionCommand(
            verb: "fork",
            sessionId: id,
            cwd: session.cwd,
            codexPath: codexPath
        )
        do {
            try TerminalLauncher.openTerminal(running: cmd)
            setAgencyStatus("Opened `codex fork` in Terminal")
        } catch {
            agencyError = error.localizedDescription
        }
    }

    func revealSessionSummary(_ session: SessionSummary) {
        agencyError = nil
        do {
            try TerminalLauncher.revealInFinder(path: session.path)
            setAgencyStatus("Revealed rollout in Finder")
        } catch {
            agencyError = error.localizedDescription
        }
    }

    private func launchSessionVerb(_ action: AgencyAction, node: GraphNode?) -> Bool {
        agencyError = nil
        guard let target = resolveLaunchTarget(for: node) else {
            agencyError = "Load a session first."
            return false
        }
        let verb = action == .resume ? "resume" : "fork"
        guard let codexPath = resolvedCodexPathForLaunch() else { return false }
        let cmd = TerminalLauncher.codexSessionCommand(
            verb: verb,
            sessionId: target.sessionId,
            cwd: target.cwd,
            codexPath: codexPath
        )
        do {
            try TerminalLauncher.openTerminal(running: cmd)
            let who = target.isSubagentTarget ? "subagent" : "session"
            setAgencyStatus("Opened `codex \(verb)` (\(who)) in Terminal")
            return true
        } catch {
            agencyError = error.localizedDescription
            return false
        }
    }

    private func resolvedCodexPathForLaunch() -> String? {
        guard let path = CodexCLI.resolveExecutablePath() else {
            agencyError = "Codex CLI not found. \(CodexCLI.installHint)"
            return nil
        }
        return path
    }

    private func setAgencyStatus(_ text: String) {
        agencyStatus = text
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            if self.agencyStatus == text {
                self.agencyStatus = nil
            }
        }
    }

    // MARK: - Better title enhancement

    func enhanceTitlesWithAI() async {
        guard let graph else {
            enhanceError = "Load a session first."
            return
        }
        await titleEnhancer.cancelCurrentRequest()
        let requestID = UUID()
        titleEnhancementRequestID = requestID
        isEnhancingTitles = true
        enhanceError = nil
        defer {
            if titleEnhancementRequestID == requestID {
                isEnhancingTitles = false
            }
        }

        do {
            let result = try await titleEnhancer.enhanceTitles(for: graph)
            guard titleEnhancementRequestID == requestID,
                  self.graph?.session.sessionId == result.sessionId
            else { return }
            TitleEnhancementCache.save(result)
            aiTitles = result.titles
            aiTitlesModel = result.model
            hasAITitles = !result.titles.isEmpty
        } catch {
            guard titleEnhancementRequestID == requestID else { return }
            enhanceError = error.localizedDescription
        }
    }

    func clearAITitles() {
        guard let sessionId = graph?.session.sessionId else {
            aiTitles = [:]
            hasAITitles = false
            aiTitlesModel = nil
            return
        }
        TitleEnhancementCache.clear(sessionId: sessionId)
        aiTitles = [:]
        hasAITitles = false
        aiTitlesModel = nil
        enhanceError = nil
    }

    private func loadCachedTitles(for sessionId: String) {
        if let cached = TitleEnhancementCache.load(sessionId: sessionId), !cached.titles.isEmpty {
            aiTitles = cached.titles
            aiTitlesModel = cached.model
            hasAITitles = true
        } else {
            aiTitles = [:]
            aiTitlesModel = nil
            hasAITitles = false
        }
    }

    // MARK: - Outline helpers

    func outlineRoots() -> [OutlineRow] {
        guard let graph else { return [] }
        let byId = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        var rows: [OutlineRow] = []
        for id in graph.spine {
            guard let node = byId[id] else { continue }
            rows.append(OutlineRow(id: node.id, node: node, depth: 0))
        }
        return rows
    }

    func children(of node: GraphNode) -> [GraphNode] {
        guard let graph else { return [] }
        let byId = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        return node.children.compactMap { byId[$0] }
    }
}

enum GraphLoadResult {
    case loaded
    case failed
    case superseded
}

/// One frame on the parent→child session drill stack.
struct SessionNavFrame: Hashable, Identifiable {
    var id: String { path }
    let path: String
    let sessionId: String
    let title: String
    let summary: SessionSummary?
}
