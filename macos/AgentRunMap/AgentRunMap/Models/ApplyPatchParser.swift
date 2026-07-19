import Foundation

/// Parses Codex `apply_patch` payloads into per-file ops and display lines.
enum ApplyPatchParser {
    struct FileOp: Hashable, Sendable {
        /// `add` | `update` | `delete`
        let op: String
        let path: String
        let body: String
    }

    struct DiffLine: Identifiable, Hashable, Sendable {
        enum Kind: Hashable, Sendable {
            case context
            case add
            case remove
            case header
            case meta
        }

        let id: Int
        let kind: Kind
        let text: String
    }

    private static let headerRegex: NSRegularExpression = {
        // swiftlint:disable:next force_try
        try! NSRegularExpression(
            pattern: #"(?:^|\n)[ \t]*\*\*\*[ \t]*(Update|Add|Delete)[ \t]+File:[ \t]*([^\n]+)"#,
            options: [.caseInsensitive]
        )
    }()

    private static let endPatchRegex: NSRegularExpression = {
        // swiftlint:disable:next force_try
        try! NSRegularExpression(
            pattern: #"(?:^|\n)[ \t]*\*\*\*[ \t]*End[ \t]+Patch\b"#,
            options: [.caseInsensitive]
        )
    }()

    /// Normalize escaped dumps and extract the patch document string.
    static func normalize(_ raw: String) -> String {
        var text = raw
        text = text.replacingOccurrences(of: "\r\n", with: "\n")
        text = text.replacingOccurrences(of: "\r", with: "\n")

        // Decode exactly one wrapper layer only when file headers are not
        // already separated by real newlines. This preserves source literals
        // such as `"\\n"`, represented as `"\\\\n"` inside a JS string.
        let currentRange = NSRange(location: 0, length: (text as NSString).length)
        let headerMatch = headerRegex.firstMatch(in: text, range: currentRange)
        let matchedPathContainsEscapedNewline: Bool = {
            guard let headerMatch, headerMatch.numberOfRanges >= 3 else { return false }
            return (text as NSString).substring(with: headerMatch.range(at: 2)).contains("\\n")
        }()
        if text.contains("\\n"), headerMatch == nil || matchedPathContainsEscapedNewline {
            text = decodeEscapeLayer(text)
        }

        // Prefer *** Begin Patch … *** End Patch when present.
        if let begin = text.range(of: #"\*\*\*\s*Begin Patch\b"#, options: [.regularExpression, .caseInsensitive]) {
            if let end = text.range(
                of: #"\*\*\*\s*End Patch\b"#,
                options: [.regularExpression, .caseInsensitive],
                range: begin.lowerBound..<text.endIndex
            ) {
                text = String(text[begin.lowerBound..<end.upperBound])
            } else {
                text = String(text[begin.lowerBound...])
            }
        }
        return text
    }

    /// Decode one JS/JSON-like string escape layer without touching inner escapes.
    private static func decodeEscapeLayer(_ text: String) -> String {
        var output = ""
        output.reserveCapacity(text.count)
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            let nextIndex = text.index(after: index)
            if character == "\\", nextIndex < text.endIndex {
                let next = text[nextIndex]
                let replacement: Character?
                switch next {
                case "n": replacement = "\n"
                case "t": replacement = "\t"
                case "r": replacement = "\r"
                case "\"": replacement = "\""
                case "'": replacement = "'"
                case "\\": replacement = "\\"
                default: replacement = nil
                }
                if let replacement {
                    output.append(replacement)
                    index = text.index(after: nextIndex)
                    continue
                }
            }
            output.append(character)
            index = nextIndex
        }
        return output
    }

    /// Parse all file ops from an apply_patch input string.
    static func parse(_ raw: String) -> [FileOp] {
        var text = normalize(raw)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }

        let nsFull = text as NSString
        let fullRange = NSRange(location: 0, length: nsFull.length)
        if let end = endPatchRegex.firstMatch(in: text, range: fullRange),
           end.numberOfRanges >= 1
        {
            let cut = end.range.location
            if cut > 0, cut <= nsFull.length {
                text = nsFull.substring(to: cut)
            }
        }

        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        let matches = headerRegex.matches(in: text, range: range)
        guard !matches.isEmpty else { return [] }

        var ops: [FileOp] = []
        for (index, match) in matches.enumerated() {
            guard match.numberOfRanges >= 3 else { continue }
            let opRaw = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let op: String
            if opRaw.hasPrefix("add") {
                op = "add"
            } else if opRaw.hasPrefix("delete") {
                op = "delete"
            } else {
                op = "update"
            }
            var path = ns.substring(with: match.range(at: 2))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            path = path.trimmingCharacters(in: CharacterSet(charactersIn: "`\"'"))
            guard !path.isEmpty else { continue }

            let bodyStart = match.range.location + match.range.length
            let bodyEnd: Int
            if index + 1 < matches.count {
                bodyEnd = matches[index + 1].range.location
            } else {
                bodyEnd = ns.length
            }
            var body = ""
            if bodyStart < bodyEnd, bodyStart >= 0, bodyEnd <= ns.length {
                body = ns.substring(with: NSRange(location: bodyStart, length: bodyEnd - bodyStart))
                body = body.trimmingCharacters(in: CharacterSet(charactersIn: "\n"))
            }
            if body.count > 12_000 {
                body = String(body.prefix(12_000)) + "\n…"
            }
            ops.append(FileOp(op: op, path: path, body: body))
        }
        return ops
    }

    /// Body for a specific path from a multi-file patch (first match wins).
    static func body(for path: String, in raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let ops = parse(raw)
        if let exact = ops.first(where: { $0.path == path }) {
            return exact.body
        }
        // Basename fallback when paths are relative vs absolute.
        let name = URL(fileURLWithPath: path).lastPathComponent
        return ops.first(where: {
            URL(fileURLWithPath: $0.path).lastPathComponent == name
        })?.body
    }

    /// Turn a patch body into colored diff lines for the inspector.
    static func diffLines(from body: String, op: String = "update") -> [DiffLine] {
        let text = normalize(body)
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if op == "delete" {
                return [DiffLine(id: 0, kind: .meta, text: "(file deleted)")]
            }
            if op == "add" {
                return [DiffLine(id: 0, kind: .meta, text: "(empty add)")]
            }
            return [DiffLine(id: 0, kind: .meta, text: "(no hunk text retained)")]
        }

        var lines: [DiffLine] = []
        var index = 0
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            let kind: DiffLine.Kind
            if line.hasPrefix("@@") || line.hasPrefix("***") {
                kind = .header
            } else if line.hasPrefix("+") {
                kind = .add
            } else if line.hasPrefix("-") {
                kind = .remove
            } else if line.hasPrefix("\\") {
                kind = .meta
            } else {
                kind = .context
            }
            lines.append(DiffLine(id: index, kind: kind, text: line))
            index += 1
            if index > 2_000 {
                lines.append(DiffLine(id: index, kind: .meta, text: "… (diff truncated)"))
                break
            }
        }
        return lines
    }

    /// Resolve the best patch body for a filmstrip touch.
    static func resolveBody(for touch: DiskTouch, nodes: [GraphNode]) -> String {
        if let body = touch.body, !body.isEmpty { return body }
        guard let node = nodes.first(where: { $0.id == touch.nodeId }) else { return "" }

        let entries = node.toolIO.filter { entry in
            if let seq = touch.seq, entry.seq == seq { return true }
            if let callId = touch.callId, entry.callId == callId { return true }
            return entry.family == "patch"
        }
        for entry in entries {
            if let body = body(for: touch.path, in: entry.input), !body.isEmpty {
                return body
            }
        }
        // Last resort: any patch input on the node for this basename.
        for entry in node.toolIO {
            if let body = body(for: touch.path, in: entry.input), !body.isEmpty {
                return body
            }
        }
        return ""
    }
}
