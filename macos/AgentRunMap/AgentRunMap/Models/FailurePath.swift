import Foundation

/// Computes which node IDs belong on a "failure & recovery" path for map dimming.
enum FailurePath {
    /// Nodes that should stay fully visible when failure-highlight mode is on.
    static func highlightedIDs(in graph: RunGraphPayload) -> Set<String> {
        let byId = Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0) })
        var keep = Set<String>()

        // All failed nodes + ancestors on the spine + their failed siblings' parents.
        let failed = graph.nodes.filter { $0.status == "failed" }
        for node in failed {
            keep.insert(node.id)
            // Keep parent turn / goal if this is a branch child
            if let parent = parentOf(node.id, in: graph) {
                keep.insert(parent.id)
            }
        }

        // Recovery: after a failed turn (or failed work), the next non-failed spine node
        let spine = graph.spine.compactMap { byId[$0] }
        for (i, node) in spine.enumerated() {
            let kids = node.children.compactMap { byId[$0] }
            let hadFail = node.status == "failed" || kids.contains { $0.status == "failed" }
            if hadFail {
                keep.insert(node.id)
                for k in kids where k.status == "failed" {
                    keep.insert(k.id)
                }
                // Next spine station is the recovery / continuation
                if i + 1 < spine.count {
                    keep.insert(spine[i + 1].id)
                }
                // Edits/verifies after a failed child in the same turn
                for k in kids where k.kind == "edit" || k.kind == "verify" || k.kind == "command" {
                    keep.insert(k.id)
                }
            }
        }

        // Always keep goal so the map still has an anchor
        if let goal = graph.nodes.first(where: { $0.kind == "goal" || $0.id == "goal" }) {
            keep.insert(goal.id)
        }

        // If nothing failed, highlight nothing special (UI will treat empty as "no dim")
        if failed.isEmpty {
            return []
        }
        return keep
    }

    private static func parentOf(_ id: String, in graph: RunGraphPayload) -> GraphNode? {
        graph.nodes.first { $0.children.contains(id) }
    }
}
