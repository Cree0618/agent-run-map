import Foundation

// MARK: - Session list (`codex_run_graph.py --list --json`)

struct SessionListResponse: Codable, Sendable {
    let sessions: [SessionSummary]
}

struct SessionSummary: Codable, Identifiable, Hashable, Sendable {
    var id: String { path }
    let path: String
    let sessionId: String?
    let title: String
    let cwd: String?
    let isSubagent: Bool
    let inProgress: Bool
    let sizeKb: Int
    let mtime: Double

    enum CodingKeys: String, CodingKey {
        case path
        case sessionId = "session_id"
        case title
        case cwd
        case isSubagent = "is_subagent"
        case inProgress = "in_progress"
        case sizeKb = "size_kb"
        case mtime
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        path = try container.decode(String.self, forKey: .path)
        sessionId = try container.decodeIfPresent(String.self, forKey: .sessionId)
        title = try container.decode(String.self, forKey: .title)
        cwd = try container.decodeIfPresent(String.self, forKey: .cwd)
        isSubagent = try container.decodeIfPresent(Bool.self, forKey: .isSubagent) ?? false
        inProgress = try container.decodeIfPresent(Bool.self, forKey: .inProgress) ?? false
        sizeKb = try container.decode(Int.self, forKey: .sizeKb)
        mtime = try container.decode(Double.self, forKey: .mtime)
    }

    var projectName: String {
        if let cwd, !cwd.isEmpty {
            return URL(fileURLWithPath: cwd).lastPathComponent
        }
        return "—"
    }

    var modified: Date {
        Date(timeIntervalSince1970: mtime)
    }

    /// One-line base name for the session list (before fork numbering).
    var listBaseTitle: String {
        var t = title
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty {
            t = projectName
        }
        // Strip an existing trailing " (N)" so we re-number consistently.
        if let range = t.range(of: #"\s*\(\d+\)\s*$"#, options: .regularExpression) {
            t = String(t[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if t.isEmpty { return "Untitled" }
        // Keep the row readable in a narrow sidebar.
        if t.count > 56 {
            return String(t.prefix(55)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
        }
        return t
    }
}

/// Builds Codex-style list labels: first session keeps the base title; forks get ` (2)`, ` (3)`, …
enum SessionListLabeler {
    /// path → display title
    static func labels(for sessions: [SessionSummary]) -> [String: String] {
        var groups: [String: [SessionSummary]] = [:]
        for session in sessions {
            groups[session.listBaseTitle, default: []].append(session)
        }

        var result: [String: String] = [:]
        for (base, group) in groups {
            // Oldest first → original unnumbered, later forks get higher numbers (Codex-style).
            let ordered = group.sorted { $0.mtime < $1.mtime }
            if ordered.count == 1, let only = ordered.first {
                result[only.path] = base
                continue
            }
            for (index, session) in ordered.enumerated() {
                if index == 0 {
                    result[session.path] = base
                } else {
                    result[session.path] = "\(base) (\(index + 1))"
                }
            }
        }
        return result
    }
}

// MARK: - Run graph (`codex_run_graph.py --json <rollout>`)

struct RunGraphPayload: Codable, Sendable {
    let session: GraphSession
    let stats: GraphStats
    let spine: [String]
    let nodes: [GraphNode]
    /// Session-scoped apply_patch filmstrip (optional for older graphs).
    let disk: DiskIndex?

    enum CodingKeys: String, CodingKey {
        case session, stats, spine, nodes, disk
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        session = try c.decode(GraphSession.self, forKey: .session)
        stats = try c.decode(GraphStats.self, forKey: .stats)
        spine = try c.decodeIfPresent([String].self, forKey: .spine) ?? []
        nodes = try c.decodeIfPresent([GraphNode].self, forKey: .nodes) ?? []
        disk = try c.decodeIfPresent(DiskIndex.self, forKey: .disk)
    }

    init(
        session: GraphSession,
        stats: GraphStats,
        spine: [String],
        nodes: [GraphNode],
        disk: DiskIndex? = nil
    ) {
        self.session = session
        self.stats = stats
        self.spine = spine
        self.nodes = nodes
        self.disk = disk
    }
}

// MARK: - Disk filmstrip (apply_patch touches)

/// One file operation from an `apply_patch` call, ordered chronologically.
struct DiskTouch: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let seq: Int?
    let callId: String?
    let ts: String?
    let nodeId: String
    let path: String
    /// `add` | `update` | `delete`
    let op: String
    let status: String?
    /// Bounded patch body for this file (may be nil; UI falls back to tool_io).
    let body: String?

    enum CodingKeys: String, CodingKey {
        case id, seq, ts, path, op, status, body
        case callId = "call_id"
        case nodeId = "node_id"
    }

    var opLabel: String {
        switch op.lowercased() {
        case "add": return "Add"
        case "delete": return "Delete"
        default: return "Update"
        }
    }

    var fileName: String {
        URL(fileURLWithPath: path).lastPathComponent
    }
}

/// Aggregate per unique path across the whole run.
struct DiskFileSummary: Codable, Identifiable, Hashable, Sendable {
    var id: String { path }
    let path: String
    let ops: [String]
    let firstTs: String?
    let lastTs: String?
    let touchCount: Int
    let nodeIds: [String]
    let status: String?

    enum CodingKeys: String, CodingKey {
        case path, ops, status
        case firstTs = "first_ts"
        case lastTs = "last_ts"
        case touchCount = "touch_count"
        case nodeIds = "node_ids"
    }

    var fileName: String {
        URL(fileURLWithPath: path).lastPathComponent
    }
}

/// Session-level disk change index emitted by `codex_run_graph.py`.
struct DiskIndex: Codable, Sendable {
    let touches: [DiskTouch]
    let files: [DiskFileSummary]
    let touchesOverflow: Int
    let filesOverflow: Int
    let fileCount: Int
    let touchCount: Int
    let addCount: Int
    let updateCount: Int
    let deleteCount: Int

    enum CodingKeys: String, CodingKey {
        case touches, files
        case touchesOverflow = "touches_overflow"
        case filesOverflow = "files_overflow"
        case fileCount = "file_count"
        case touchCount = "touch_count"
        case addCount = "add_count"
        case updateCount = "update_count"
        case deleteCount = "delete_count"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        touches = try c.decodeIfPresent([DiskTouch].self, forKey: .touches) ?? []
        files = try c.decodeIfPresent([DiskFileSummary].self, forKey: .files) ?? []
        touchesOverflow = try c.decodeIfPresent(Int.self, forKey: .touchesOverflow) ?? 0
        filesOverflow = try c.decodeIfPresent(Int.self, forKey: .filesOverflow) ?? 0
        fileCount = try c.decodeIfPresent(Int.self, forKey: .fileCount) ?? files.count
        touchCount = try c.decodeIfPresent(Int.self, forKey: .touchCount) ?? touches.count
        addCount = try c.decodeIfPresent(Int.self, forKey: .addCount)
            ?? touches.filter { $0.op == "add" }.count
        updateCount = try c.decodeIfPresent(Int.self, forKey: .updateCount)
            ?? touches.filter { $0.op == "update" }.count
        deleteCount = try c.decodeIfPresent(Int.self, forKey: .deleteCount)
            ?? touches.filter { $0.op == "delete" }.count
    }

    init(
        touches: [DiskTouch] = [],
        files: [DiskFileSummary] = [],
        touchesOverflow: Int = 0,
        filesOverflow: Int = 0,
        fileCount: Int = 0,
        touchCount: Int = 0,
        addCount: Int = 0,
        updateCount: Int = 0,
        deleteCount: Int = 0
    ) {
        self.touches = touches
        self.files = files
        self.touchesOverflow = touchesOverflow
        self.filesOverflow = filesOverflow
        self.fileCount = fileCount
        self.touchCount = touchCount
        self.addCount = addCount
        self.updateCount = updateCount
        self.deleteCount = deleteCount
    }

    var isEmpty: Bool { touches.isEmpty && files.isEmpty }

    /// Fallback when the graph JSON has no `disk` block (older parser / partial payload).
    static func rebuilt(from nodes: [GraphNode]) -> DiskIndex {
        var touches: [DiskTouch] = []
        var seenPhysicalTouches = Set<String>()
        for node in nodes {
            let patchEntries = node.toolIO.filter { entry in
                if entry.family == "patch" { return true }
                if let input = entry.input, input.contains("***"), input.contains("File:") {
                    return true
                }
                return false
            }
            if patchEntries.isEmpty, node.kind == "edit", !node.files.isEmpty {
                for path in node.files {
                    touches.append(
                        DiskTouch(
                            id: "touch_\(node.id)_\(path)",
                            seq: nil,
                            callId: nil,
                            ts: node.tsStart,
                            nodeId: node.id,
                            path: path,
                            op: "update",
                            status: node.status,
                            body: nil
                        )
                    )
                }
                continue
            }
            for entry in patchEntries {
                let ops = ApplyPatchParser.parse(entry.input ?? "")
                let fallback = ops.isEmpty
                    ? node.files.map { ApplyPatchParser.FileOp(op: "update", path: $0, body: "") }
                    : ops
                for (opIndex, op) in fallback.enumerated() {
                    let id: String
                    let physicalKey: String?
                    if let seq = entry.seq {
                        id = "touch_seq_\(seq)_\(opIndex)_\(op.path)"
                        physicalKey = "seq\u{1f}\(seq)\u{1f}\(op.op)\u{1f}\(op.path)\u{1f}\(opIndex)"
                    } else if let callId = entry.callId, !callId.isEmpty {
                        id = "touch_call_\(callId)_\(opIndex)_\(op.path)"
                        physicalKey = "call\u{1f}\(callId)\u{1f}\(op.op)\u{1f}\(op.path)\u{1f}\(opIndex)"
                    } else {
                        id = "touch_node_\(node.id)_\(opIndex)_\(op.path)"
                        physicalKey = nil
                    }
                    if let physicalKey, !seenPhysicalTouches.insert(physicalKey).inserted {
                        continue
                    }
                    touches.append(
                        DiskTouch(
                            id: id,
                            seq: entry.seq,
                            callId: entry.callId,
                            ts: node.tsStart,
                            nodeId: node.id,
                            path: op.path,
                            op: op.op,
                            status: entry.status ?? node.status,
                            body: op.body.isEmpty ? nil : String(op.body.prefix(8_000))
                        )
                    )
                }
            }
        }

        var byPath: [String: (ops: [String], first: String?, last: String?, count: Int, nodes: [String], status: String?)] = [:]
        for touch in touches {
            if var bucket = byPath[touch.path] {
                bucket.ops.append(touch.op)
                bucket.count += 1
                bucket.last = touch.ts ?? bucket.last
                if !bucket.nodes.contains(touch.nodeId) {
                    bucket.nodes.append(touch.nodeId)
                }
                if touch.status == "failed" { bucket.status = "failed" }
                byPath[touch.path] = bucket
            } else {
                byPath[touch.path] = (
                    [touch.op],
                    touch.ts,
                    touch.ts,
                    1,
                    [touch.nodeId],
                    touch.status
                )
            }
        }
        let files: [DiskFileSummary] = byPath.keys.sorted().map { path in
            let b = byPath[path]!
            return DiskFileSummary(
                path: path,
                ops: b.ops,
                firstTs: b.first,
                lastTs: b.last,
                touchCount: b.count,
                nodeIds: b.nodes,
                status: b.status
            )
        }
        return DiskIndex(
            touches: touches,
            files: files,
            touchesOverflow: 0,
            filesOverflow: 0,
            fileCount: files.count,
            touchCount: touches.count,
            addCount: touches.filter { $0.op == "add" }.count,
            updateCount: touches.filter { $0.op == "update" }.count,
            deleteCount: touches.filter { $0.op == "delete" }.count
        )
    }
}

struct GraphSession: Codable, Sendable {
    let sessionId: String
    let rolloutPath: String
    let cwd: String?
    let branch: String?
    let title: String?
    let threadSource: String?
    let parentSessionId: String?
    let startedAt: String?
    let updatedAt: String?
    let inProgress: Bool?

    enum CodingKeys: String, CodingKey {
        case sessionId = "session_id"
        case rolloutPath = "rollout_path"
        case cwd
        case branch
        case title
        case threadSource = "thread_source"
        case parentSessionId = "parent_session_id"
        case startedAt = "started_at"
        case updatedAt = "updated_at"
        case inProgress = "in_progress"
    }
}

struct GraphStats: Codable, Sendable {
    let normalizedEvents: Int?
    let nodeCount: Int?
    let spineCount: Int?
    let turnCount: Int?
    let turnCountFull: Int?
    let highlightsOmitted: Int?
    let subagentCount: Int?
    let toolCalls: Int?
    let userMessages: Int?
    let usedPlanSpine: Bool?
    let highlights: Bool?
    let failedTools: Int?
    let okTools: Int?

    enum CodingKeys: String, CodingKey {
        case normalizedEvents = "normalized_events"
        case nodeCount = "node_count"
        case spineCount = "spine_count"
        case turnCount = "turn_count"
        case turnCountFull = "turn_count_full"
        case highlightsOmitted = "highlights_omitted"
        case subagentCount = "subagent_count"
        case toolCalls = "tool_calls"
        case userMessages = "user_messages"
        case usedPlanSpine = "used_plan_spine"
        case highlights
        case failedTools = "failed_tools"
        case okTools = "ok_tools"
    }
}

/// One tool call's I/O crumbs for the inspector (capped text from the graph script).
struct ToolIOEntry: Codable, Hashable, Identifiable, Sendable {
    var id: String {
        if let callId, !callId.isEmpty { return callId }
        if let seq { return "seq-\(seq)" }
        return "fallback-\(Self.stableIdentityHash(of: self))"
    }

    let seq: Int?
    let callId: String?
    let family: String?
    let command: String?
    let input: String?
    let output: String?
    let status: String?
    let exitCode: Int?

    enum CodingKeys: String, CodingKey {
        case seq, family, command, input, output, status
        case callId = "call_id"
        case exitCode = "exit_code"
    }

    /// Older graph payloads may omit both sequence and call id. SwiftUI still
    /// needs an id that stays the same across redraws, so hash the bounded
    /// decoded fields instead of creating a new UUID on every access.
    private static func stableIdentityHash(of entry: ToolIOEntry) -> String {
        let fields = [
            entry.family,
            entry.command,
            entry.input,
            entry.output,
            entry.status,
            entry.exitCode.map(String.init),
        ]
        var hash: UInt64 = 14_695_981_039_346_656_037
        for field in fields {
            for byte in (field ?? "").utf8 {
                hash ^= UInt64(byte)
                hash &*= 1_099_511_628_211
            }
            hash ^= 0x1f
            hash &*= 1_099_511_628_211
        }
        return String(hash, radix: 16)
    }
}

struct GraphNode: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let kind: String
    let title: String
    let status: String
    let tsStart: String
    let tsEnd: String?
    let toolCalls: Int
    let files: [String]
    let sampleCommands: [String]
    let summaryText: String?
    let childSessionId: String?
    let children: [String]
    let depthHint: Int
    let toolIO: [ToolIOEntry]
    /// Codex turn UUID when known (for mid-run fork via app-server).
    let turnId: String?

    enum CodingKeys: String, CodingKey {
        case id, kind, title, status
        case tsStart = "ts_start"
        case tsEnd = "ts_end"
        case toolCalls = "tool_calls"
        case files
        case sampleCommands = "sample_commands"
        case summaryText = "summary_text"
        case childSessionId = "child_session_id"
        case children
        case depthHint = "depth_hint"
        case toolIO = "tool_io"
        case turnId = "turn_id"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decode(String.self, forKey: .kind)
        title = try c.decode(String.self, forKey: .title)
        status = try c.decode(String.self, forKey: .status)
        tsStart = try c.decode(String.self, forKey: .tsStart)
        tsEnd = try c.decodeIfPresent(String.self, forKey: .tsEnd)
        toolCalls = try c.decodeIfPresent(Int.self, forKey: .toolCalls) ?? 0
        files = try c.decodeIfPresent([String].self, forKey: .files) ?? []
        sampleCommands = try c.decodeIfPresent([String].self, forKey: .sampleCommands) ?? []
        summaryText = try c.decodeIfPresent(String.self, forKey: .summaryText)
        childSessionId = try c.decodeIfPresent(String.self, forKey: .childSessionId)
        children = try c.decodeIfPresent([String].self, forKey: .children) ?? []
        depthHint = try c.decodeIfPresent(Int.self, forKey: .depthHint) ?? 0
        toolIO = try c.decodeIfPresent([ToolIOEntry].self, forKey: .toolIO) ?? []
        turnId = try c.decodeIfPresent(String.self, forKey: .turnId)
    }

    /// Memberwise init for local merges / tests.
    init(
        id: String,
        kind: String,
        title: String,
        status: String,
        tsStart: String,
        tsEnd: String?,
        toolCalls: Int = 0,
        files: [String] = [],
        sampleCommands: [String] = [],
        summaryText: String? = nil,
        childSessionId: String? = nil,
        children: [String] = [],
        depthHint: Int = 0,
        toolIO: [ToolIOEntry] = [],
        turnId: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.status = status
        self.tsStart = tsStart
        self.tsEnd = tsEnd
        self.toolCalls = toolCalls
        self.files = files
        self.sampleCommands = sampleCommands
        self.summaryText = summaryText
        self.childSessionId = childSessionId
        self.children = children
        self.depthHint = depthHint
        self.toolIO = toolIO
        self.turnId = turnId
    }

    /// Elapsed seconds when both timestamps parse.
    var durationSeconds: TimeInterval? {
        guard let end = tsEnd,
              let s = Self.parseISO(tsStart),
              let e = Self.parseISO(end)
        else { return nil }
        return max(0, e.timeIntervalSince(s))
    }

    var durationLabel: String {
        guard let s = durationSeconds else { return "—" }
        if s < 1 { return "<1s" }
        if s < 60 { return "\(Int(s.rounded()))s" }
        let m = Int(s) / 60
        let r = Int(s) % 60
        if m < 60 { return r == 0 ? "\(m)m" : "\(m)m \(r)s" }
        let h = m / 60
        let rm = m % 60
        return rm == 0 ? "\(h)h" : "\(h)h \(rm)m"
    }

    private static func parseISO(_ iso: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: iso) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: iso)
    }

    var systemImage: String {
        switch kind {
        case "goal": return "flag.fill"
        case "turn": return "text.bubble"
        case "plan_step": return "checklist"
        case "explore": return "magnifyingglass"
        case "edit": return "pencil"
        case "verify": return "checkmark.shield"
        case "command": return "terminal"
        case "subagent": return "person.2"
        case "compact": return "ellipsis"
        case "cluster": return "square.stack.3d.up"
        default: return "circle"
        }
    }

    var statusSymbol: String {
        switch status {
        case "done", "ok": return "✓"
        case "failed": return "✗"
        case "active": return "●"
        case "aborted": return "!"
        default: return "·"
        }
    }
}

// MARK: - Outline helpers

struct OutlineRow: Identifiable, Hashable {
    let id: String
    let node: GraphNode
    let depth: Int
}
