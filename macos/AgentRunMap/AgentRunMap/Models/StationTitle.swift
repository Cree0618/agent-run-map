import Foundation

/// Short, human-readable station / outline titles from raw graph node text.
enum StationTitle {
    static let maxLength = 34

    static func shorten(_ node: GraphNode, role: Role = .generic) -> String {
        switch role {
        case .goal:
            return withPrefix("Goal", base: humanize(node.title, preferUserPrompt: true, toolCalls: node.toolCalls, kind: node.kind))
        case .subagent:
            return humanizeSubagent(node)
        case .generic:
            return humanize(
                node.title,
                preferUserPrompt: node.kind == "turn" || node.kind == "goal",
                toolCalls: node.toolCalls,
                kind: node.kind
            )
        }
    }

    enum Role {
        case goal
        case subagent
        case generic
    }

    // MARK: - Core

    private static func humanize(
        _ raw: String,
        preferUserPrompt: Bool,
        toolCalls: Int = 0,
        kind: String = ""
    ) -> String {
        var t = raw
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Strip common wrappers
        t = t.replacingOccurrences(of: #"^Goal\s*[·•\-:]?\s*"#, with: "", options: .regularExpression)

        if let phase = phaseTitle(from: t, toolCalls: toolCalls, kind: kind) {
            return clip(phase)
        }
        if let cmd = commandTitle(from: t) {
            return clip(cmd)
        }
        if let sub = extractSubagentName(t) {
            return clip(sub.replacingOccurrences(of: "_", with: " "))
        }

        // Markdown / review dumps → first meaningful line
        if t.hasPrefix("#") {
            t = t.replacingOccurrences(of: #"^#+\s*"#, with: "", options: .regularExpression)
        }

        // Plan dumps / ALL-CAPS implement directives
        let lower = t.lowercased()
        if lower.hasPrefix("please implement") || lower.hasPrefix("implement this plan") {
            return clip("Implement plan")
        }
        if lower.contains("implement this plan") && t.count > 40 {
            return clip("Implement plan")
        }
        if lower.hasPrefix("okay, i'm down") || lower.hasPrefix("ok, i'm down") {
            return clip(firstClause(t))
        }

        // Prefer first sentence / clause for long user prompts
        if preferUserPrompt || t.count > maxLength {
            t = firstClause(t)
        }

        return clip(t)
    }

    private static func humanizeSubagent(_ node: GraphNode) -> String {
        if let name = extractSubagentName(node.title) {
            return clip(name.replacingOccurrences(of: "_", with: " "))
        }
        // "spawn_agent foo" / "foo → uuid"
        let t = node.title
        if let arrow = t.range(of: "→") {
            return clip(
                String(t[..<arrow.lowerBound])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "_", with: " ")
            )
        }
        return clip(humanize(t, preferUserPrompt: false))
    }

    private static func phaseTitle(from t: String, toolCalls: Int = 0, kind: String = "") -> String? {
        let lower = t.lowercased()
        if lower.hasPrefix("explored") {
            if let n = firstInt(in: t) { return n == 1 ? "Explore" : "Explore (\(n))" }
            return "Explore"
        }
        if lower.hasPrefix("edited") {
            if let n = firstInt(in: t) { return n == 1 ? "Edit files" : "Edit \(n) files" }
            return "Edit files"
        }
        if lower.hasPrefix("verify") || lower.contains("pytest") || lower.contains("unittest") {
            return t.hasPrefix("✗") || lower.contains("fail") ? "Verify failed" : "Verify"
        }
        // Cluster overflow — never use the first integer in the title (that is the
        // *group* count). Tool total comes from node.toolCalls; the map badge shows it.
        if kind == "cluster"
            || lower.hasPrefix("…+")
            || lower.hasPrefix("...+")
            || lower.contains("more clusters")
            || lower.contains("more work groups")
        {
            return "More work"
        }
        if lower == "context compacted" || lower.contains("context compacted") {
            return "Context compacted"
        }
        return nil
    }

    private static func commandTitle(from t: String) -> String? {
        let lower = t.lowercased()
        // JS / tools wrappers
        if lower.contains("tools.apply_patch") || lower.hasPrefix("patch ") {
            return "Apply patch"
        }
        if lower.contains("update_plan") {
            return "Update plan"
        }
        if lower.hasPrefix("ssh ") || lower.contains("ssh wsl") || lower.contains("ssh -") {
            if lower.contains("nvidia-smi") { return "Remote GPU check" }
            if lower.contains("nsys") || lower.contains("nsight") { return "Nsight capture" }
            if lower.contains("pytest") || lower.contains("unittest") { return "Remote tests" }
            return "Remote shell"
        }
        if lower.contains("nvidia-smi") { return "GPU status" }
        if lower.hasPrefix("cd ") && lower.contains("pytest") { return "Run tests" }
        if lower.contains("pytest") { return "Run tests" }
        if lower.contains("unittest") { return "Unit tests" }
        if lower.contains("py_compile") { return "Compile check" }
        if lower.hasPrefix("scp ") { return "Copy files" }
        if lower.contains("git ") && (lower.contains("status") || lower.contains("diff")) {
            return "Git status"
        }
        // Long shell one-liners
        if lower.hasPrefix("const ") || lower.hasPrefix("python3 -") || lower.hasPrefix("python -") {
            if t.count > 40 { return "Run command" }
        }
        if (lower.hasPrefix("cd ") || lower.contains("&&")) && t.count > 48 {
            return "Run command"
        }
        return nil
    }

    private static func extractSubagentName(_ t: String) -> String? {
        let patterns = [
            #"spawn_agent\s+([\w.-]+)"#,
            #"^([\w.-]+)\s*→"#,
            #"/root/([\w.-]+)"#,
            #"subagent\s+\w+:\s*.*/([\w.-]+)"#,
        ]
        for p in patterns {
            if let regex = try? NSRegularExpression(pattern: p, options: .caseInsensitive) {
                let range = NSRange(t.startIndex..<t.endIndex, in: t)
                if let m = regex.firstMatch(in: t, options: [], range: range),
                   m.numberOfRanges > 1,
                   let r = Range(m.range(at: 1), in: t)
                {
                    return String(t[r])
                }
            }
        }
        return nil
    }

    private static func firstClause(_ t: String) -> String {
        let delimiters = CharacterSet(charactersIn: ".!?\n")
        if let r = t.rangeOfCharacter(from: delimiters) {
            let head = String(t[..<r.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if head.count >= 12 { return head }
        }
        // First ~8 words
        let words = t.split(separator: " ")
        if words.count > 8 {
            return words.prefix(8).joined(separator: " ")
        }
        return t
    }

    private static func firstInt(in s: String) -> Int? {
        if let regex = try? NSRegularExpression(pattern: #"(\d+)"#),
           let m = regex.firstMatch(in: s, range: NSRange(s.startIndex..<s.endIndex, in: s)),
           let r = Range(m.range(at: 1), in: s)
        {
            return Int(s[r])
        }
        return nil
    }

    private static func withPrefix(_ prefix: String, base: String) -> String {
        let b = base.trimmingCharacters(in: .whitespacesAndNewlines)
        if b.lowercased().hasPrefix(prefix.lowercased()) { return clip(b) }
        return clip("\(prefix) · \(b)")
    }

    private static func clip(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count > maxLength else { return t.isEmpty ? "Untitled" : t }
        return String(t.prefix(maxLength - 1)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    /// True when two titles are essentially the same user intent (for goal/turn dedupe).
    static func similar(_ a: String, _ b: String) -> Bool {
        let na = normalize(a)
        let nb = normalize(b)
        if na.isEmpty || nb.isEmpty { return false }
        if na == nb { return true }
        if na.contains(nb) || nb.contains(na) { return true }
        // token overlap
        let ta = Set(na.split(separator: " ").filter { $0.count > 2 })
        let tb = Set(nb.split(separator: " ").filter { $0.count > 2 })
        guard !ta.isEmpty, !tb.isEmpty else { return false }
        let inter = ta.intersection(tb).count
        let union = ta.union(tb).count
        return Double(inter) / Double(union) >= 0.55
    }

    private static func normalize(_ s: String) -> String {
        s.lowercased()
            .replacingOccurrences(of: #"^goal\s*[·•\-:]?\s*"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"[^\w\s]"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
