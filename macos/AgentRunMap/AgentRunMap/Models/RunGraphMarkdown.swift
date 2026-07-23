import Foundation

/// Builds a bounded, agent-oriented Markdown handoff of a run map.
///
/// Intended for pasting into another AI agent: session metadata, Mermaid
/// topology, spine narrative, child work, failures (with capped tool I/O),
/// and files. Uses display titles when provided (including better titles).
enum RunGraphMarkdown {
    /// Soft caps so the clipboard stays useful without dumping full rollouts.
    private static let maxSpineTurns = 32
    private static let maxChildDepth = 4
    private static let maxQuoteChars = 2_400
    private static let maxFenceChars = 2_000
    private static let maxCommandChars = 240
    private static let maxTitleLine = 120
    private static let maxFailedNodes = 12
    private static let maxFailedIOPerNode = 4
    private static let maxMermaidNodes = 48
    private static let maxFilesListed = 80

    static func export(
        graph: RunGraphPayload,
        titleFor: (GraphNode) -> String,
        throughNodeId: String? = nil,
        focusNodeId: String? = nil,
        generatedBy: String = "Agent Run Map"
    ) -> String {
        let byId = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        let session = graph.session
        let stats = graph.stats
        let focusId = focusNodeId ?? throughNodeId
        let focusNode = focusId.flatMap { byId[$0] }
        let spineCutoff = spineCutoffId(
            graph: graph,
            byId: byId,
            throughNodeId: throughNodeId ?? focusNodeId
        )
        let fullScopedSpine = spineCutoff.map {
            prefixSpine(graph.spine, through: $0, byId: byId)
        } ?? graph.spine
        let scopedSpine = spineCutoff == nil
            ? fullScopedSpine
            : limitedSpine(fullScopedSpine, byId: byId, maxTurns: maxSpineTurns)
        let scopedNodeIDs: Set<String>
        if spineCutoff != nil {
            // Goal.children points at every spine station, so seed its id but do
            // not traverse through it or the prefix would expand to the full run.
            var ids = reachableNodeIDs(
                from: scopedSpine.filter { byId[$0]?.kind != "goal" },
                byId: byId
            )
            if let goalId = scopedSpine.first(where: { byId[$0]?.kind == "goal" }) {
                ids.insert(goalId)
            }
            if let focusId {
                ids.formUnion(reachableNodeIDs(from: [focusId], byId: byId))
            }
            scopedNodeIDs = ids
        } else {
            scopedNodeIDs = Set(graph.nodes.map(\.id))
        }
        let scopedNodes = graph.nodes.filter { scopedNodeIDs.contains($0.id) }
        let scopedById = Dictionary(uniqueKeysWithValues: scopedNodes.map { ($0.id, $0) })
        var lines: [String] = []

        lines += [
            "# Codex run handoff",
            "",
            "> Deterministic export of the run’s visible map: intent, topology, actions,",
            "> outcomes, and failure evidence. Suitable for another AI agent to continue work.",
            "> Hidden chain-of-thought and uncapped raw logs are intentionally excluded.",
            "",
        ]
        if let focusNode {
            let label = oneLine(titleFor(focusNode), maxTitleLine)
            lines += [
                "> **Scoped handoff** — continue from station `\(focusNode.id)` "
                    + "(\(kindLabel(focusNode.kind)): \(label)).",
                "> Conversation branch only; the working tree is **not** restored to this point.",
                "",
            ]
            if let turnId = focusNode.turnId, !turnId.isEmpty {
                lines += ["> Codex turn id: `\(turnId)`", ""]
            }
        }
        lines += [
            "## Session",
            "",
            "| Field | Value |",
            "| --- | --- |",
            "| Session ID | \(tableText(session.sessionId)) |",
            "| Project | \(tableText(session.cwd)) |",
            "| Branch | \(tableText(session.branch)) |",
            "| Started | \(tableText(session.startedAt)) |",
            "| Updated | \(tableText(session.updatedAt)) |",
            "| Thread | \(tableText(session.threadSource)) |",
            "| Title | \(tableText(session.title)) |",
        ]
        if let parent = session.parentSessionId, !parent.isEmpty {
            lines.append("| Parent session | \(tableText(parent)) |")
        }

        var mode = (stats.usedPlanSpine == true) ? "plan steps" : "user turns"
        if stats.highlights == true {
            mode += ", highlights only"
        }
        lines += [
            "",
            "## Run summary",
            "",
            "- Structure: **\(mode)**",
            "- Nodes: **\(stats.nodeCount ?? graph.nodes.count)** · spine stations: **\(stats.spineCount ?? graph.spine.count)**",
            "- Turns: **\(stats.turnCount ?? 0)**"
                + (stats.turnCountFull.map { " (full session: \($0))" } ?? ""),
            "- Tool calls: **\(stats.toolCalls ?? 0)** "
                + "(\(stats.okTools ?? 0) successful, \(stats.failedTools ?? 0) failed)",
            "- User messages: **\(stats.userMessages ?? 0)**",
            "- Subagents: **\(stats.subagentCount ?? 0)**",
        ]
        if let omitted = stats.highlightsOmitted, omitted > 0 {
            lines.append(
                "- Filtering: **\(omitted)** Q&A-only turn(s) omitted in the map (enable *Full turns* and reload to include them)."
            )
        }

        // MARK: Topology (Mermaid + ASCII)
        lines += ["", "## Map topology", ""]
        lines += mermaidBlock(spine: scopedSpine, byId: scopedById, titleFor: titleFor)
        lines += ["", "### Spine (linear)", ""]
        lines += asciiSpine(spine: scopedSpine, byId: scopedById, titleFor: titleFor)

        // MARK: Goal
        let goal = byId["goal"] ?? graph.nodes.first(where: { $0.kind == "goal" })
        if let goal {
            lines += ["", "## Primary goal", ""]
            let display = titleFor(goal)
            if display != goal.title, !display.isEmpty {
                lines.append("- **Map title:** \(oneLine(display, maxTitleLine))")
                lines.append("- **Full request:**")
                lines.append("")
            }
            lines += quote(goal.title, limit: maxQuoteChars)
        }

        // MARK: Focused station (when scoped)
        if let focusNode, focusNode.kind != "goal" {
            lines += ["", "## Focus station", ""]
            lines += [
                "- **\(statusLabel(focusNode.status)) · \(kindLabel(focusNode.kind)):** "
                    + oneLine(titleFor(focusNode), maxTitleLine),
                "- Node id: `\(focusNode.id)`",
            ]
            if let turnId = focusNode.turnId, !turnId.isEmpty {
                lines.append("- Codex turn id: `\(turnId)`")
            }
            if !focusNode.files.isEmpty {
                lines.append(
                    "- Files: " + focusNode.files.map { inlineCode($0) }.joined(separator: ", ")
                )
            }
            if !focusNode.sampleCommands.isEmpty {
                lines.append("- Representative commands:")
                for command in focusNode.sampleCommands.prefix(4) {
                    lines.append("  - \(inlineCode(oneLine(command, maxCommandChars)))")
                }
            }
            if let summary = focusNode.summaryText,
               !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                lines += ["", "#### Focus outcome / summary", ""]
                lines += quote(summary, limit: maxQuoteChars)
            }
            let failedIO = focusNode.toolIO.filter { $0.status == "failed" }
            if !failedIO.isEmpty {
                lines += ["", "#### Focus tool evidence", ""]
                for entry in failedIO.prefix(maxFailedIOPerNode) {
                    let command = entry.command ?? entry.family ?? "(command unavailable)"
                    lines += ["", "**Command**", ""]
                    lines += fence(command, language: "sh", limit: 1_000)
                    let out = ToolIOFormatter.displayText(entry.output)
                    if !out.isEmpty {
                        lines += ["", "**Output excerpt**", ""]
                        lines += fence(out, language: "text", limit: maxFenceChars)
                    }
                }
            }
            lines.append("")
        }

        // MARK: Narrative
        lines += ["", "## Execution narrative", ""]
        let visible: [String]
        if spineCutoff != nil {
            // Keep the focus and a bounded amount of prior context. The scoped
            // node set uses the same limited spine, so files and failure
            // evidence cannot grow with an unbounded session prefix either.
            visible = scopedSpine
        } else {
            visible = limitedSpine(graph.spine, byId: byId, maxTurns: maxSpineTurns)
        }
        var ordinal = 0
        for nodeId in visible {
            if nodeId.hasPrefix("__elide_") {
                let omitted = nodeId.split(separator: "_").last.flatMap { Int($0) } ?? 0
                lines += ["_… \(omitted) middle turn(s) omitted from this export for length._", ""]
                continue
            }
            guard let node = byId[nodeId] else { continue }
            if node.kind == "goal" { continue }
            ordinal += 1
            let status = statusLabel(node.status)
            let kind = kindLabel(node.kind)
            let mapTitle = titleFor(node)
            let isFocus = focusNode?.id == node.id
            lines += [
                "### \(ordinal). \(status) · \(kind) · \(oneLine(mapTitle, maxTitleLine))"
                    + (isFocus ? " ← **focus**" : ""),
                "",
                "- Node id: `\(node.id)`",
                "- Time: `\(node.tsStart.isEmpty ? "unknown" : node.tsStart)`"
                    + (node.tsEnd.map { " → `\($0)`" } ?? "")
                    + " · duration **\(node.durationLabel)**",
                "- Tool calls: **\(node.toolCalls)**",
                "- Status: **\(status)**",
            ]
            if let turnId = node.turnId, !turnId.isEmpty {
                lines.append("- Codex turn id: `\(turnId)`")
            }
            if mapTitle != node.title, !node.title.isEmpty {
                lines += ["- Request / raw title:", ""]
                lines += quote(node.title, limit: maxQuoteChars)
            } else if node.title.count > maxTitleLine || node.title.contains("\n") {
                lines += ["- Request / context:", ""]
                lines += quote(node.title, limit: maxQuoteChars)
            }
            if !node.files.isEmpty {
                lines.append(
                    "- Files: " + node.files.map { inlineCode($0) }.joined(separator: ", ")
                )
            }
            if !node.sampleCommands.isEmpty {
                lines.append("- Representative commands:")
                for command in node.sampleCommands.prefix(4) {
                    lines.append("  - \(inlineCode(oneLine(command, maxCommandChars)))")
                }
            }

            let children = node.children.compactMap { byId[$0] }
            if !children.isEmpty {
                lines += ["", "#### Work performed", ""]
                var seen = Set<String>()
                for child in children {
                    appendChild(
                        child,
                        byId: byId,
                        titleFor: titleFor,
                        depth: 0,
                        seen: &seen,
                        lines: &lines
                    )
                }
            }

            if let summary = node.summaryText, !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                lines += ["", "#### Outcome", ""]
                lines += quote(summary, limit: maxQuoteChars)
            }
            lines.append("")
        }

        // MARK: Failures
        let failed = scopedNodes.filter { $0.status == "failed" }
        if !failed.isEmpty {
            lines += ["## Failure evidence", ""]
            for node in failed.prefix(maxFailedNodes) {
                lines += [
                    "### \(kindLabel(node.kind)) · \(oneLine(titleFor(node), 100))",
                    "",
                    "- Node id: `\(node.id)` · status **Failed**",
                ]
                let evidence = node.toolIO.filter { $0.status == "failed" }
                if evidence.isEmpty {
                    lines.append(
                        "- Marked failed on the map, but no bounded tool I/O was retained for this node."
                    )
                }
                for entry in evidence.prefix(maxFailedIOPerNode) {
                    let command = entry.command ?? entry.family ?? "(command unavailable)"
                    lines += ["", "**Command**", ""]
                    lines += fence(command, language: "sh", limit: 1_000)
                    let out = ToolIOFormatter.displayText(entry.output)
                    if !out.isEmpty {
                        lines += ["", "**Output excerpt**", ""]
                        lines += fence(out, language: "text", limit: maxFenceChars)
                    }
                    let inp = ToolIOFormatter.displayText(entry.input)
                    if !inp.isEmpty, inp.count <= 800 {
                        lines += ["", "**Input excerpt**", ""]
                        lines += fence(inp, language: "text", limit: 800)
                    }
                }
                lines.append("")
            }
        }

        // MARK: Files
        var seenFiles = Set<String>()
        var touched: [String] = []
        for node in scopedNodes {
            for path in node.files where seenFiles.insert(path).inserted {
                touched.append(path)
            }
        }
        if !touched.isEmpty {
            lines += ["## Files referenced", ""]
            for path in touched.prefix(maxFilesListed) {
                lines.append("- \(inlineCode(path))")
            }
            if touched.count > maxFilesListed {
                lines.append("- _… +\(touched.count - maxFilesListed) more_")
            }
            lines.append("")
        }

        // MARK: Provenance
        lines += [
            "## Provenance",
            "",
            "- Source rollout: \(inlineCode(session.rolloutPath))",
            "- Generated by **\(generatedBy)** from the loaded run graph.",
            "- Tool inputs/outputs are bounded; consult the source rollout for complete logs.",
            "- Paste this document into an agent chat to continue from the same run context.",
            "",
        ]

        return lines.joined(separator: "\n")
    }

    // MARK: - Children

    private static func appendChild(
        _ child: GraphNode,
        byId: [String: GraphNode],
        titleFor: (GraphNode) -> String,
        depth: Int,
        seen: inout Set<String>,
        lines: inout [String]
    ) {
        guard depth <= maxChildDepth else { return }
        guard seen.insert(child.id).inserted else { return }

        let indent = String(repeating: "  ", count: depth)
        let status = statusLabel(child.status)
        let kind = kindLabel(child.kind)
        let metrics = child.toolCalls > 0
            ? "; \(child.toolCalls) tool call\(child.toolCalls == 1 ? "" : "s")"
            : ""
        lines.append(
            "\(indent)- **\(status) · \(kind):** \(oneLine(titleFor(child), 140))\(metrics)"
        )
        if !child.files.isEmpty {
            lines.append(
                "\(indent)  - Files: " + child.files.prefix(8).map { inlineCode($0) }.joined(separator: ", ")
            )
        }
        for command in child.sampleCommands.prefix(3) {
            lines.append("\(indent)  - Command: \(inlineCode(oneLine(command, maxCommandChars)))")
        }
        if child.status == "failed" {
            if let failedOut = child.toolIO.first(where: { $0.status == "failed" }) {
                let snippet = ToolIOFormatter.preview(failedOut.output, maxLength: 160)
                if !snippet.isEmpty {
                    lines.append("\(indent)  - Failure: \(snippet)")
                }
            }
        }
        for nestedId in child.children {
            if let nested = byId[nestedId] {
                appendChild(
                    nested,
                    byId: byId,
                    titleFor: titleFor,
                    depth: depth + 1,
                    seen: &seen,
                    lines: &lines
                )
            }
        }
    }

    // MARK: - Mermaid topology

    private static func mermaidBlock(
        spine: [String],
        byId: [String: GraphNode],
        titleFor: (GraphNode) -> String
    ) -> [String] {
        var lines: [String] = [
            "```mermaid",
            "flowchart TD",
            "  %% Run map spine and primary child work",
        ]

        var declared = Set<String>()
        var edgeCount = 0
        let maxEdges = 80

        func mid(_ id: String) -> String {
            // Mermaid node ids must be safe identifiers.
            let cleaned = id
                .replacingOccurrences(of: #"[^A-Za-z0-9_]"#, with: "_", options: .regularExpression)
            return cleaned.isEmpty ? "n" : (cleaned.first!.isNumber ? "n_\(cleaned)" : cleaned)
        }

        func ensureNode(_ node: GraphNode, ordinal: Int? = nil) {
            guard declared.insert(node.id).inserted else { return }
            guard declared.count <= maxMermaidNodes else { return }
            let status = shortStatus(node.status)
            let kind = kindLabel(node.kind)
            let title = oneLine(titleFor(node), 48)
            let prefix = ordinal.map { "\($0). " } ?? ""
            // Mermaid traditional string labels need <br/> for line breaks;
            // a literal "\n" sequence renders as the characters \n.
            let label = "\(status) \(kind)<br/>\(prefix)\(escapeMermaid(title))"
            let shape: String
            switch node.kind {
            case "goal":
                shape = "\(mid(node.id))([\"\(label)\"])"
            case "subagent":
                shape = "\(mid(node.id)){{\"\(label)\"}}"
            default:
                if node.status == "failed" {
                    shape = "\(mid(node.id))[\"\(label)\"]:::failed"
                } else {
                    shape = "\(mid(node.id))[\"\(label)\"]"
                }
            }
            lines.append("  \(shape)")
        }

        // Spine chain
        let spineNodes = limitedSpine(spine, byId: byId, maxTurns: maxSpineTurns)
            .compactMap { id -> GraphNode? in
                if id.hasPrefix("__elide_") { return nil }
                return byId[id]
            }

        var spineOrdinal = 0
        for (index, node) in spineNodes.enumerated() {
            if node.kind != "goal" { spineOrdinal += 1 }
            ensureNode(node, ordinal: node.kind == "goal" ? nil : spineOrdinal)
            if index + 1 < spineNodes.count {
                let next = spineNodes[index + 1]
                ensureNode(next, ordinal: next.kind == "goal" ? nil : spineOrdinal + 1)
                if edgeCount < maxEdges {
                    lines.append("  \(mid(node.id)) --> \(mid(next.id))")
                    edgeCount += 1
                }
            }

            // Attach a few direct children so the map shows branching work.
            for childId in node.children.prefix(4) {
                guard let child = byId[childId] else { continue }
                guard declared.count < maxMermaidNodes else { break }
                ensureNode(child)
                if edgeCount < maxEdges {
                    lines.append("  \(mid(node.id)) --> \(mid(child.id))")
                    edgeCount += 1
                }
            }
        }

        lines += [
            "  classDef failed fill:#3b1515,stroke:#f87171,color:#fecaca",
            "```",
        ]
        return lines
    }

    private static func asciiSpine(
        spine: [String],
        byId: [String: GraphNode],
        titleFor: (GraphNode) -> String
    ) -> [String] {
        let visible = limitedSpine(spine, byId: byId, maxTurns: maxSpineTurns)
        var lines: [String] = ["```text"]
        var ordinal = 0
        for nodeId in visible {
            if nodeId.hasPrefix("__elide_") {
                let omitted = nodeId.split(separator: "_").last.flatMap { Int($0) } ?? 0
                lines.append("  … (\(omitted) turns omitted)")
                continue
            }
            guard let node = byId[nodeId] else { continue }
            if node.kind == "goal" {
                lines.append("● GOAL  \(oneLine(titleFor(node), 72))  [\(shortStatus(node.status))]")
            } else {
                ordinal += 1
                let marker = node.status == "failed" ? "✗" : "○"
                lines.append(
                    "\(marker) \(String(format: "%02d", ordinal))  \(kindLabel(node.kind).padding(toLength: 10, withPad: " ", startingAt: 0))  \(oneLine(titleFor(node), 64))  [\(shortStatus(node.status))] · \(node.toolCalls) tools"
                )
            }
            // One-line child summary under each station
            let kids = node.children.compactMap { byId[$0] }.prefix(5)
            for (i, child) in kids.enumerated() {
                let branch = i == kids.count - 1 ? "└─" : "├─"
                lines.append(
                    "   \(branch) \(shortStatus(child.status)) \(kindLabel(child.kind)): \(oneLine(titleFor(child), 56))"
                )
            }
        }
        lines.append("```")
        return lines
    }

    // MARK: - Spine elision

    private static func limitedSpine(
        _ spine: [String],
        byId: [String: GraphNode],
        maxTurns: Int
    ) -> [String] {
        let body = spine.filter { $0 != "goal" }
        // Keep goal at front if present.
        var result: [String] = spine.contains("goal") ? ["goal"] : []

        let turns = body.filter { byId[$0]?.kind == "turn" }
        guard turns.count > maxTurns else {
            result.append(contentsOf: body)
            return result
        }

        let firstCount = maxTurns / 2
        let keep = Set(turns.prefix(firstCount) + turns.suffix(maxTurns - firstCount))
        var omitted = 0
        for id in body {
            if let node = byId[id], node.kind == "turn", !keep.contains(id) {
                omitted += 1
                continue
            }
            if omitted > 0 {
                result.append("__elide_\(omitted)")
                omitted = 0
            }
            result.append(id)
        }
        if omitted > 0 {
            result.append("__elide_\(omitted)")
        }
        return result
    }

    /// Resolve the spine station that owns `throughNodeId` (self if on spine, else parent turn/plan_step).
    private static func spineCutoffId(
        graph: RunGraphPayload,
        byId: [String: GraphNode],
        throughNodeId: String?
    ) -> String? {
        guard let throughNodeId, !throughNodeId.isEmpty else { return nil }
        let spineSet = Set(graph.spine)
        if spineSet.contains(throughNodeId) { return throughNodeId }

        // Build child → parent map from node children lists.
        var parentOf: [String: String] = [:]
        for node in graph.nodes {
            for childId in node.children {
                parentOf[childId] = node.id
            }
        }
        var current: String? = throughNodeId
        var guardCount = 0
        while let id = current, guardCount < 32 {
            if spineSet.contains(id) { return id }
            current = parentOf[id]
            guardCount += 1
        }
        // Fallback: first spine node that lists throughNodeId in its subtree.
        for spineId in graph.spine {
            if subtreeContains(spineId, target: throughNodeId, byId: byId) {
                return spineId
            }
        }
        return nil
    }

    private static func subtreeContains(
        _ rootId: String,
        target: String,
        byId: [String: GraphNode],
        depth: Int = 0
    ) -> Bool {
        guard depth < 12, let root = byId[rootId] else { return false }
        if root.children.contains(target) { return true }
        return root.children.contains { subtreeContains($0, target: target, byId: byId, depth: depth + 1) }
    }

    /// Keep spine entries from the start through `through` inclusive (goal + prefix).
    private static func prefixSpine(
        _ spine: [String],
        through: String,
        byId: [String: GraphNode]
    ) -> [String] {
        var result: [String] = []
        for id in spine {
            result.append(id)
            if id == through { break }
            // If `through` was elided, stop at the last real turn before elision when we pass it?
            // Prefer exact match only.
            _ = byId
        }
        // If cutoff never appeared (filtered out), return original spine.
        if !result.contains(through), !spine.contains(through) {
            return spine
        }
        return result
    }

    private static func reachableNodeIDs(
        from roots: [String],
        byId: [String: GraphNode]
    ) -> Set<String> {
        var visited = Set<String>()
        var pending = roots
        while let id = pending.popLast() {
            guard visited.insert(id).inserted, let node = byId[id] else { continue }
            pending.append(contentsOf: node.children)
        }
        return visited
    }

    // MARK: - Formatting helpers

    private static func statusLabel(_ status: String) -> String {
        switch status {
        case "done", "ok": return "Completed"
        case "failed": return "Failed"
        case "active": return "Active"
        case "aborted": return "Aborted"
        case "abandoned": return "Abandoned"
        case "unknown": return "Unknown"
        default: return status.capitalized
        }
    }

    private static func shortStatus(_ status: String) -> String {
        switch status {
        case "done", "ok": return "OK"
        case "failed": return "FAIL"
        case "active": return "RUN"
        case "aborted": return "ABORT"
        case "abandoned": return "DROP"
        default: return status.uppercased()
        }
    }

    private static func kindLabel(_ kind: String) -> String {
        kind.replacingOccurrences(of: "_", with: " ").capitalized
    }

    private static func tableText(_ value: String?) -> String {
        guard let value, !value.isEmpty else { return "—" }
        return value
            .replacingOccurrences(of: "|", with: "\\|")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
    }

    private static func inlineCode(_ value: String) -> String {
        let flat = value.split(whereSeparator: \.isNewline).joined(separator: " ")
        if flat.contains("`") {
            return "`` \(flat) ``"
        }
        return "`\(flat)`"
    }

    private static func oneLine(_ value: String, _ max: Int) -> String {
        var t = value
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if t.count > max {
            t = String(t.prefix(max - 1)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
        }
        return t
    }

    private static func quote(_ value: String, limit: Int) -> [String] {
        var text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.count > limit {
            text = String(text.prefix(limit - 1)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
        }
        if text.isEmpty { return ["> _(empty)_"] }
        return text.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            line.isEmpty ? ">" : "> \(line)"
        }
    }

    private static func fence(_ value: String, language: String, limit: Int) -> [String] {
        var text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.count > limit {
            text = String(text.prefix(limit - 1)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
        }
        // Avoid breaking the fence if the body contains long backtick runs.
        var tick = 3
        if let match = text.range(of: #"`+"#, options: .regularExpression) {
            let run = text[match].count
            tick = max(3, run + 1)
        }
        let fence = String(repeating: "`", count: tick)
        return ["\(fence)\(language)", text, fence]
    }

    private static func escapeMermaid(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "'")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "[", with: "(")
            .replacingOccurrences(of: "]", with: ")")
            .replacingOccurrences(of: "{", with: "(")
            .replacingOccurrences(of: "}", with: ")")
            .replacingOccurrences(of: "#", with: "")
    }
}
