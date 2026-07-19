import Foundation

/// Normalizes Codex tool input/output blobs into readable plain text for the inspector.
///
/// Codex often stores outputs as JSON content parts:
/// ```json
/// [{"type":"input_text","text":"line1\\nline2"}, ...]
/// ```
/// We unwrap those so the UI shows real newlines instead of raw JSON.
enum ToolIOFormatter {
    static func displayText(_ raw: String?) -> String {
        guard let raw else { return "" }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed == "{}" || trimmed == "[]" || trimmed == "null" { return "" }

        if let data = trimmed.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data)
        {
            let flat = flatten(obj)
            if !flat.isEmpty { return flat }
        }

        return unescapeLiterals(trimmed)
    }

    /// Short one-line preview for collapsed rows.
    static func preview(_ raw: String?, maxLength: Int = 96) -> String {
        let full = displayText(raw)
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard full.count > maxLength else { return full }
        return String(full.prefix(maxLength - 1)) + "…"
    }

    // MARK: - Private

    private static func flatten(_ value: Any, depth: Int = 0) -> String {
        if depth > 8 { return String(describing: value) }

        if let s = value as? String {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty { return "" }
            // Nested JSON string
            if (t.hasPrefix("[") || t.hasPrefix("{")),
               let data = t.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data)
            {
                let inner = flatten(obj, depth: depth + 1)
                if !inner.isEmpty { return inner }
            }
            return unescapeLiterals(s)
        }

        if let arr = value as? [Any] {
            // Codex content-part array
            var parts: [String] = []
            var allParts = true
            for item in arr {
                guard let dict = item as? [String: Any],
                      let type = dict["type"] as? String
                else {
                    allParts = false
                    break
                }
                switch type {
                case "input_text", "output_text", "text":
                    parts.append(flatten(dict["text"] as Any? ?? "", depth: depth + 1))
                case "input_image", "image", "image_url":
                    parts.append("[image]")
                default:
                    if let text = dict["text"] {
                        parts.append(flatten(text, depth: depth + 1))
                    } else {
                        allParts = false
                    }
                }
            }
            if allParts, !parts.isEmpty {
                return parts.joined()
            }
            let chunks = arr.map { flatten($0, depth: depth + 1) }.filter { !$0.isEmpty }
            return chunks.joined(separator: "\n")
        }

        if let dict = value as? [String: Any] {
            for key in ["text", "output", "content", "message", "stdout", "stderr", "result"] {
                if let v = dict[key] {
                    let inner = flatten(v, depth: depth + 1)
                    if !inner.isEmpty { return inner }
                }
            }
            // Pretty-print remaining structured data
            if let data = try? JSONSerialization.data(
                withJSONObject: dict,
                options: [.prettyPrinted, .sortedKeys]
            ),
               let s = String(data: data, encoding: .utf8)
            {
                return s
            }
            return String(describing: dict)
        }

        if let n = value as? NSNumber {
            // Avoid "1" / "0" as booleans weirdness for plain numbers
            return n.stringValue
        }

        return String(describing: value)
    }

    private static func unescapeLiterals(_ s: String) -> String {
        var out = s
        // Only rewrite when it looks like escaped newlines, not real ones.
        if out.contains("\\n"), !out.contains("\n") {
            out = out
                .replacingOccurrences(of: "\\n", with: "\n")
                .replacingOccurrences(of: "\\t", with: "\t")
                .replacingOccurrences(of: "\\r", with: "\r")
        }
        return out
    }
}
