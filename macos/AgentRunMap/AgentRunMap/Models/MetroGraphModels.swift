import CoreGraphics
import Foundation

enum MetroStationKind: Hashable {
    case goal
    case turn
    case pivot(PivotReason)
    case failed
    case subagent
    /// Work branch — phase drives marker/route color.
    case activity(ActivityPhase)
    case outcome
}

/// Work-station phase (explore / edit / verify / …) for kind-colored markers.
enum ActivityPhase: String, Hashable, CaseIterable {
    case explore
    case edit
    case verify
    case command
    case cluster
    case other

    init(nodeKind: String) {
        switch nodeKind {
        case "explore": self = .explore
        case "edit": self = .edit
        case "verify": self = .verify
        case "command": self = .command
        case "cluster": self = .cluster
        default: self = .other
        }
    }

    var legendLabel: String {
        switch self {
        case .explore: return "Explore"
        case .edit: return "Edit"
        case .verify: return "Verify"
        case .command: return "Command"
        case .cluster: return "Cluster"
        case .other: return "Work"
        }
    }
}

enum PivotReason: String, Hashable {
    case recoveredFromFailure = "Recovered from failure"
    case spawnedSubagent = "Spawned subagents"
    case explicitReversal = "Changed direction"
}

enum MetroRouteKind: Hashable {
    case main
    case failed
    case subagent
    case activity(ActivityPhase)
}

enum MetroLabelSide: Hashable {
    case left
    case right
}

struct MetroStation: Identifiable, Hashable {
    let id: String
    let nodeID: String
    let title: String
    let subtitle: String?
    let activityBadge: String?
    let position: CGPoint
    let kind: MetroStationKind
    let labelSide: MetroLabelSide
    let status: String
}

struct MetroRoute: Identifiable, Hashable {
    let id: String
    let kind: MetroRouteKind
    let points: [CGPoint]
}

struct MetroGraphLayout: Hashable {
    let stations: [MetroStation]
    let routes: [MetroRoute]
    let canvasSize: CGSize
    let mainX: CGFloat
    let startLabel: String
    let endLabel: String
    /// Wall-clock span from session start → last update (e.g. "47m", "2h 15m").
    let durationLabel: String
    /// Whether any left-lane stations exist (for header chrome).
    let hasLeftBranches: Bool
    let hasRightBranches: Bool
}

/// Metro layout — **strict column grid**:
/// - Center column `mainX`: goal + user turns
/// - Left column `leftX`: subagents (or left half of work if no subagents)
/// - Right column `rightX`: work / failures
///
/// All circles on a side share the same X. Branch Y is centered on the parent
/// with fixed spacing so stacks are even. Orthogonal T-junction routes only.
struct MetroGraphBuilder {
    private let topPadding: CGFloat = 140
    private let bottomPadding: CGFloat = 160
    /// Minimum vertical distance between consecutive main-line stations.
    private let minSpineGap: CGFloat = 160
    /// Vertical spacing between stacked branch circles on one side.
    private let branchSpacing: CGFloat = 72
    private let mainX: CGFloat = 520
    /// Single aligned columns (not multi-lane scatter).
    private let leftX: CGFloat = 260
    private let rightX: CGFloat = 780
    private let canvasWidth: CGFloat = 1_100
    /// Max activity stations per spine node (per side after split).
    private let maxActivityBranches = 3
    /// Extra pixels per second of wall time when time-scaled layout is on (capped).
    private let timeScalePxPerSecond: CGFloat = 0.35
    private let maxTimeGap: CGFloat = 420

    func build(
        from graph: RunGraphPayload,
        titleOverrides: [String: String] = [:],
        timeScaled: Bool = true
    ) -> MetroGraphLayout {
        let nodesByID = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        let spineNodes = dedupeSpine(graph.spine.compactMap { nodesByID[$0] })
        let spineIDs = Set(spineNodes.map(\.id))

        guard !spineNodes.isEmpty else {
            return MetroGraphLayout(
                stations: [], routes: [],
                canvasSize: CGSize(width: canvasWidth, height: 500),
                mainX: mainX, startLabel: "", endLabel: "", durationLabel: "",
                hasLeftBranches: false, hasRightBranches: false
            )
        }

        var stations: [MetroStation] = []
        var routes: [MetroRoute] = []
        var mainPoints: [CGPoint] = []
        var hasLeft = false
        var hasRight = false

        // Precompute per-spine branch lists so row height can grow for tall stacks.
        struct Row {
            let node: GraphNode
            let left: [GraphNode]
            let right: [GraphNode]
        }
        var rows: [Row] = []
        for node in spineNodes {
            let localChildren = node.children
                .compactMap { nodesByID[$0] }
                .filter { !spineIDs.contains($0.id) }
                .filter { $0.kind != "compact" }

            let subagents = localChildren.filter { $0.kind == "subagent" }
            let activities = selectActivityBranches(from: localChildren)

            var left: [GraphNode] = []
            var right: [GraphNode] = []
            if !subagents.isEmpty {
                left = subagents
                right = activities
            } else if activities.count > 1 {
                let mid = (activities.count + 1) / 2
                left = Array(activities.prefix(mid))
                right = Array(activities.suffix(from: mid))
            } else {
                right = activities
            }
            rows.append(Row(node: node, left: left, right: right))
        }

        var cursorY = topPadding
        for (index, row) in rows.enumerated() {
            let stackHeight = branchStackHeight(
                leftCount: row.left.count,
                rightCount: row.right.count
            )
            // Topology floor so branches never collide.
            var band = max(minSpineGap, stackHeight + 48)
            // Time axis: stretch gaps by wall-clock delta between spine stations.
            if timeScaled, index > 0 {
                let prev = rows[index - 1].node
                if let dt = timeDeltaSeconds(from: prev.tsStart, to: row.node.tsStart), dt > 0 {
                    let timed = min(maxTimeGap, CGFloat(dt) * timeScalePxPerSecond)
                    band = max(band, minSpineGap + timed)
                }
            }
            let point = CGPoint(x: mainX, y: cursorY + band / 2)
            mainPoints.append(point)
            cursorY += band

            let failedWork = (row.left + row.right).filter { $0.status == "failed" }
            let pivot = pivotReason(
                node: row.node,
                previous: index > 0 ? rows[index - 1].node : nil,
                failedWork: failedWork,
                subagents: row.left.filter { $0.kind == "subagent" }
            )
            let spineKind = spineStationKind(
                node: row.node, index: index, count: rows.count, pivot: pivot
            )
            let title = displayTitle(
                for: row.node,
                role: spineKind == .goal ? .goal : .generic,
                overrides: titleOverrides
            )
            // Duration badge on spine when meaningful
            let dur = row.node.durationLabel
            let badge: String? = (dur != "—" && row.node.kind != "goal") ? dur : nil

            // Spine labels always sit just right of the main column for consistent alignment
            stations.append(
                MetroStation(
                    id: "main:\(row.node.id)",
                    nodeID: row.node.id,
                    title: title,
                    subtitle: pivot?.rawValue,
                    activityBadge: badge,
                    position: point,
                    kind: spineKind,
                    labelSide: .right,
                    status: row.node.status
                )
            )

            if !row.left.isEmpty {
                hasLeft = true
                appendAlignedBranches(
                    children: row.left,
                    parentPoint: point,
                    side: .left,
                    titleOverrides: titleOverrides,
                    stations: &stations,
                    routes: &routes
                )
            }
            if !row.right.isEmpty {
                hasRight = true
                appendAlignedBranches(
                    children: row.right,
                    parentPoint: point,
                    side: .right,
                    titleOverrides: titleOverrides,
                    stations: &stations,
                    routes: &routes
                )
            }
        }

        routes.insert(MetroRoute(id: "main", kind: .main, points: mainPoints), at: 0)
        let height = cursorY + bottomPadding
        return MetroGraphLayout(
            stations: stations,
            routes: routes,
            canvasSize: CGSize(width: canvasWidth, height: max(height, 640)),
            mainX: mainX,
            startLabel: timeLabel(graph.session.startedAt),
            endLabel: timeLabel(graph.session.updatedAt),
            durationLabel: sessionDurationLabel(
                from: graph.session.startedAt,
                to: graph.session.updatedAt
            ),
            hasLeftBranches: hasLeft,
            hasRightBranches: hasRight
        )
    }

    /// Vertical span needed so left/right stacks don't collide with neighbors.
    private func branchStackHeight(leftCount: Int, rightCount: Int) -> CGFloat {
        let n = max(leftCount, rightCount, 1)
        if n <= 1 { return 0 }
        return CGFloat(n - 1) * branchSpacing
    }

    /// Evenly stack N stations on one column, centered on parent Y.
    private func branchYs(count: Int, parentY: CGFloat) -> [CGFloat] {
        guard count > 0 else { return [] }
        if count == 1 { return [parentY] }
        let total = CGFloat(count - 1) * branchSpacing
        let start = parentY - total / 2
        return (0..<count).map { start + CGFloat($0) * branchSpacing }
    }

    // MARK: - Activity selection

    /// Pick a readable set of work stations for a turn — not every tool cluster.
    private func selectActivityBranches(from children: [GraphNode]) -> [GraphNode] {
        let work = children.filter { node in
            switch node.kind {
            case "explore", "edit", "verify", "command", "cluster":
                return true
            default:
                return false
            }
        }
        guard !work.isEmpty else { return [] }

        var picked: [GraphNode] = []
        var seenKinds = Set<String>()

        // Prefer failures first (important)
        for child in work where child.status == "failed" {
            if picked.count >= maxActivityBranches { break }
            if seenKinds.insert(child.kind).inserted || child.status == "failed" {
                // allow second failed of different kind
                if !picked.contains(where: { $0.id == child.id }) {
                    picked.append(child)
                }
            }
        }

        // Then one of each major phase in order
        for kind in ["edit", "verify", "explore", "command", "cluster"] {
            if picked.count >= maxActivityBranches { break }
            if let child = work.first(where: { $0.kind == kind && $0.status != "failed" }),
               !picked.contains(where: { $0.id == child.id })
            {
                picked.append(child)
            }
        }

        // Fill remaining slots by tool weight
        if picked.count < maxActivityBranches {
            let rest = work
                .filter { c in !picked.contains(where: { $0.id == c.id }) }
                .sorted { $0.toolCalls > $1.toolCalls }
            for child in rest {
                if picked.count >= maxActivityBranches { break }
                picked.append(child)
            }
        }

        return Array(picked.prefix(maxActivityBranches))
    }

    private func routeKind(for child: GraphNode) -> MetroRouteKind {
        if child.status == "failed" { return .failed }
        if child.kind == "subagent" { return .subagent }
        return .activity(ActivityPhase(nodeKind: child.kind))
    }

    private func branchStationKind(for child: GraphNode) -> MetroStationKind {
        if child.status == "failed" { return .failed }
        if child.kind == "subagent" { return .subagent }
        return .activity(ActivityPhase(nodeKind: child.kind))
    }

    private func spineStationKind(
        node: GraphNode, index: Int, count: Int, pivot: PivotReason?
    ) -> MetroStationKind {
        if index == 0 || node.kind == "goal" || node.id == "goal" { return .goal }
        if index == count - 1 && count > 1 {
            return node.status == "failed" ? .failed : .outcome
        }
        if let pivot { return .pivot(pivot) }
        if node.status == "failed" { return .failed }
        return .turn
    }

    // MARK: - Spine dedupe

    private func dedupeSpine(_ nodes: [GraphNode]) -> [GraphNode] {
        guard nodes.count >= 2 else { return nodes }
        var result = nodes
        let first = result[0]
        let second = result[1]
        let goalLike = first.kind == "goal" || first.id == "goal"
        guard goalLike, second.kind == "turn" else { return result }
        guard StationTitle.similar(first.title, second.title) else { return result }

        // Prefer goal station; attach first turn's *local* work children only
        // (not the whole spine). Goal.children often lists all turns — filter later
        // via spineIDs. Here we only merge summary metadata.
        result[0] = GraphNode(
            id: first.id,
            kind: "goal",
            title: first.title,
            status: first.status == "failed" ? first.status : second.status,
            tsStart: first.tsStart,
            tsEnd: second.tsEnd ?? first.tsEnd,
            toolCalls: max(first.toolCalls, second.toolCalls),
            files: first.files.isEmpty ? second.files : first.files,
            sampleCommands: first.sampleCommands.isEmpty ? second.sampleCommands : first.sampleCommands,
            summaryText: second.summaryText ?? first.summaryText,
            childSessionId: first.childSessionId,
            // Keep second's children (work under first turn); spine filter strips peer turns
            children: second.children.isEmpty ? first.children : second.children,
            depthHint: first.depthHint,
            toolIO: first.toolIO.isEmpty ? second.toolIO : first.toolIO,
            turnId: first.turnId ?? second.turnId
        )
        result.remove(at: 1)
        return result
    }

    // MARK: - Branches

    private func appendAlignedBranches(
        children: [GraphNode],
        parentPoint: CGPoint,
        side: MetroLabelSide,
        titleOverrides: [String: String],
        stations: inout [MetroStation],
        routes: inout [MetroRoute]
    ) {
        let branchX = side == .left ? leftX : rightX
        let ys = branchYs(count: children.count, parentY: parentPoint.y)

        for (i, child) in children.enumerated() {
            let endpoint = CGPoint(x: branchX, y: ys[i])
            // Orthogonal metro: out horizontally from spine, then vertical to station
            // (or straight horizontal if same Y).
            let elbow = CGPoint(x: branchX, y: parentPoint.y)
            let points: [CGPoint]
            if abs(endpoint.y - parentPoint.y) < 0.5 {
                points = [parentPoint, endpoint]
            } else {
                points = [parentPoint, elbow, endpoint]
            }

            let id = "branch:\(child.id):\(stations.count)"
            routes.append(
                MetroRoute(id: id, kind: routeKind(for: child), points: points)
            )

            let role: StationTitle.Role = child.kind == "subagent" ? .subagent : .generic
            stations.append(
                MetroStation(
                    id: id,
                    nodeID: child.id,
                    title: displayTitle(for: child, role: role, overrides: titleOverrides),
                    subtitle: branchSubtitle(for: child),
                    // Single source of truth for tool counts (avoid "27 tools" in title + "36 tools" badge).
                    activityBadge: child.toolCalls > 0
                        ? (child.toolCalls == 1 ? "1 tool" : "\(child.toolCalls) tools")
                        : nil,
                    position: endpoint,
                    kind: branchStationKind(for: child),
                    labelSide: side,
                    status: child.status
                )
            )
        }
    }

    private func displayTitle(
        for node: GraphNode,
        role: StationTitle.Role,
        overrides: [String: String]
    ) -> String {
        if let ai = overrides[node.id], !ai.isEmpty { return ai }
        return StationTitle.shorten(node, role: role)
    }


    private func branchSubtitle(for child: GraphNode) -> String {
        if child.status == "failed" {
            switch child.kind {
            case "verify": return "Tests failed"
            case "explore": return "Explore failed"
            case "edit": return "Edit failed"
            case "command": return "Command failed"
            default: return "Failed"
            }
        }
        switch child.kind {
        case "subagent": return "Subagent"
        case "explore": return "Exploration"
        case "edit": return "Edits"
        case "verify": return "Verification"
        case "command": return "Command"
        case "cluster":
            let n = child.toolCalls
            if n > 0 {
                return n == 1 ? "Collapsed · 1 tool" : "Collapsed · \(n) tools"
            }
            return "Collapsed work"
        default: return child.kind.capitalized
        }
    }

    private func pivotReason(
        node: GraphNode,
        previous: GraphNode?,
        failedWork: [GraphNode],
        subagents: [GraphNode]
    ) -> PivotReason? {
        if !subagents.isEmpty { return .spawnedSubagent }
        // Only "recovered" if previous turn failed and this one did not
        if previous?.status == "failed", node.status != "failed" {
            return .recoveredFromFailure
        }
        // Or this turn has failed verify then continued (has both fail + later success kids)
        let hasFail = failedWork.contains { $0.kind == "verify" || $0.kind == "command" }
        let hasSuccessEdit = node.status != "failed"
        if hasFail && hasSuccessEdit && previous?.status == "failed" {
            return .recoveredFromFailure
        }
        let text = "\(node.title) \(node.summaryText ?? "")".lowercased()
        let reversalTerms = ["revert", "different approach", "try different", "start over"]
        if reversalTerms.contains(where: text.contains) { return .explicitReversal }
        return nil
    }

    private func timeLabel(_ timestamp: String?) -> String {
        guard let timestamp, timestamp.count >= 16 else { return "—" }
        return String(timestamp.dropFirst(11).prefix(5))
    }

    /// Human-readable session wall time (matches node duration style).
    private func sessionDurationLabel(from start: String?, to end: String?) -> String {
        guard let start, let end,
              let da = parseISO(start), let db = parseISO(end)
        else { return "—" }
        let s = max(0, db.timeIntervalSince(da))
        if s < 1 { return "<1s" }
        if s < 60 { return "\(Int(s.rounded()))s" }
        let m = Int(s) / 60
        let r = Int(s) % 60
        if m < 60 { return r == 0 ? "\(m)m" : "\(m)m \(r)s" }
        let h = m / 60
        let rm = m % 60
        return rm == 0 ? "\(h)h" : "\(h)h \(rm)m"
    }

    private func timeDeltaSeconds(from a: String, to b: String) -> TimeInterval? {
        guard let da = parseISO(a), let db = parseISO(b) else { return nil }
        return db.timeIntervalSince(da)
    }

    private func parseISO(_ iso: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: iso) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: iso)
    }
}
