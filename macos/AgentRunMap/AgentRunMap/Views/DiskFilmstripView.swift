import AppKit
import SwiftUI

/// Session-level view of apply_patch file touches: timeline + per-file diff.
struct DiskFilmstripView: View {
    enum Grouping: String, CaseIterable, Identifiable {
        case time = "By time"
        case file = "By file"
        var id: String { rawValue }
    }

    let graph: RunGraphPayload
    let disk: DiskIndex
    @Binding var selectedTouchId: String?
    @Binding var selectedNodeId: String?

    @State private var grouping: Grouping = .time
    @State private var filterOp: String = "all" // all | add | update | delete
    @State private var search: String = ""

    private var projectCwd: String? { graph.session.cwd }

    private var filteredTouches: [DiskTouch] {
        disk.touches.filter { touch in
            if filterOp != "all", touch.op != filterOp { return false }
            if search.isEmpty { return true }
            let q = search.lowercased()
            return touch.path.lowercased().contains(q)
                || touch.fileName.lowercased().contains(q)
                || touch.nodeId.lowercased().contains(q)
        }
    }

    private var selectedTouch: DiskTouch? {
        guard let selectedTouchId else { return filteredTouches.first }
        return filteredTouches.first(where: { $0.id == selectedTouchId })
    }

    var body: some View {
        Group {
            if disk.isEmpty {
                ContentUnavailableView(
                    "No disk changes",
                    systemImage: "externaldrive",
                    description: Text("This run has no apply_patch edits in the loaded graph. Edit stations will show up here when the agent writes files.")
                )
                // Fill the center column so the parent VStack stays top-pinned
                // (otherwise the toolbar floats mid-window when Disk is empty).
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                GeometryReader { proxy in
                    HSplitView {
                        leftPane
                            .frame(
                                minWidth: 240,
                                idealWidth: 300,
                                maxWidth: 420,
                                maxHeight: .infinity
                            )
                        diffPane
                            .frame(
                                minWidth: 280,
                                maxWidth: .infinity,
                                maxHeight: .infinity
                            )
                    }
                    // HSplitView can keep its small AppKit ideal size inside a
                    // flexible SwiftUI frame. Give it the pane's exact size.
                    .frame(width: proxy.size.width, height: proxy.size.height)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // MARK: - Left: filmstrip list

    private var leftPane: some View {
        VStack(spacing: 0) {
            header
            Divider()
            controls
            Divider()
            List(selection: $selectedTouchId) {
                if grouping == .time {
                    Section("Timeline · \(filteredTouches.count) touch\(filteredTouches.count == 1 ? "" : "es")") {
                        ForEach(filteredTouches) { touch in
                            touchRow(touch)
                                .tag(touch.id)
                                .listRowInsets(EdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8))
                        }
                    }
                } else {
                    ForEach(groupedByFile, id: \.path) { group in
                        Section {
                            ForEach(group.touches) { touch in
                                touchRow(touch, showPath: false)
                                    .tag(touch.id)
                                    .listRowInsets(EdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8))
                            }
                        } header: {
                            HStack(spacing: 6) {
                                Text(group.fileName)
                                    .font(.subheadline.weight(.semibold))
                                Text("· \(group.touches.count)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text(group.path)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                    }
                }
            }
            .listStyle(.inset)
            .onChange(of: selectedTouchId) { _, newValue in
                guard let newValue,
                      let touch = disk.touches.first(where: { $0.id == newValue })
                else { return }
                selectedNodeId = touch.nodeId
            }
            .onAppear {
                syncSelectionToFilters()
            }
            .onChange(of: filterOp) { _, _ in syncSelectionToFilters() }
            .onChange(of: search) { _, _ in syncSelectionToFilters() }
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "externaldrive.fill.badge.timemachine")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text("Diff")
                    .font(.headline)
                Text(summaryLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if disk.touchesOverflow > 0 || disk.filesOverflow > 0 {
                Text("capped")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.orange.opacity(0.12), in: Capsule())
                    .help("Some touches were omitted to keep the index small")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    /// Keep the detail pane and graph selection inside the visible result set.
    private func syncSelectionToFilters() {
        guard let first = filteredTouches.first else {
            selectedTouchId = nil
            return
        }
        let touch = filteredTouches.first(where: { $0.id == selectedTouchId }) ?? first
        selectedTouchId = touch.id
        selectedNodeId = touch.nodeId
    }

    private var summaryLine: String {
        "\(disk.fileCount) file\(disk.fileCount == 1 ? "" : "s") · "
            + "\(disk.touchCount) touch\(disk.touchCount == 1 ? "" : "es") · "
            + "\(disk.addCount) add · \(disk.updateCount) update · \(disk.deleteCount) delete"
    }

    private var controls: some View {
        VStack(spacing: 8) {
            Picker("Group", selection: $grouping) {
                ForEach(Grouping.allCases) { g in
                    Text(g.rawValue).tag(g)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Filter paths…", text: $search)
                    .textFieldStyle(.plain)
                if !search.isEmpty {
                    Button {
                        search = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))

            HStack(spacing: 6) {
                opFilterChip("all", label: "All")
                opFilterChip("add", label: "Add")
                opFilterChip("update", label: "Update")
                opFilterChip("delete", label: "Delete")
                Spacer()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private func opFilterChip(_ value: String, label: String) -> some View {
        let on = filterOp == value
        return Button {
            filterOp = value
        } label: {
            Text(label)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    on ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.08),
                    in: Capsule()
                )
                .foregroundStyle(on ? Color.accentColor : Color.secondary)
        }
        .buttonStyle(.plain)
    }

    private struct FileGroup {
        let path: String
        let fileName: String
        let touches: [DiskTouch]
    }

    private var groupedByFile: [FileGroup] {
        var order: [String] = []
        var map: [String: [DiskTouch]] = [:]
        for touch in filteredTouches {
            if map[touch.path] == nil {
                order.append(touch.path)
                map[touch.path] = [touch]
            } else {
                map[touch.path]?.append(touch)
            }
        }
        return order.map { path in
            FileGroup(
                path: path,
                fileName: URL(fileURLWithPath: path).lastPathComponent,
                touches: map[path] ?? []
            )
        }
    }

    private func touchRow(_ touch: DiskTouch, showPath: Bool = true) -> some View {
        HStack(alignment: .center, spacing: 10) {
            opBadge(touch.op)
            VStack(alignment: .leading, spacing: 2) {
                Text(showPath ? touch.fileName : touch.opLabel)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                if showPath {
                    Text(touch.path)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    Text(touch.nodeId)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 2) {
                if let ts = touch.ts, !ts.isEmpty {
                    Text(shortTime(ts))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                if touch.status == "failed" {
                    Text("FAIL")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.red)
                }
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .contextMenu {
            Button("Reveal in Finder") {
                _ = TerminalLauncher.revealProjectPath(touch.path, projectCwd: projectCwd)
            }
            Button("Copy path") {
                _ = TerminalLauncher.copyToPasteboard(touch.path)
            }
            Button("Select station on map") {
                selectedNodeId = touch.nodeId
                selectedTouchId = touch.id
            }
        }
    }

    private func opBadge(_ op: String) -> some View {
        let color: Color = {
            switch op {
            case "add": return .green
            case "delete": return .red
            default: return .orange
            }
        }()
        let letter: String = {
            switch op {
            case "add": return "A"
            case "delete": return "D"
            default: return "U"
            }
        }()
        return Text(letter)
            .font(.caption2.weight(.bold).monospaced())
            .foregroundStyle(color)
            .frame(width: 22, height: 22)
            .background(color.opacity(0.15), in: RoundedRectangle(cornerRadius: 6))
    }

    // MARK: - Right: diff

    private var diffPane: some View {
        Group {
            if filteredTouches.isEmpty {
                ContentUnavailableView(
                    "No matching changes",
                    systemImage: "line.3.horizontal.decrease.circle",
                    description: Text("Change the path search or operation filter.")
                )
            } else if let touch = selectedTouch {
                VStack(spacing: 0) {
                    diffHeader(touch)
                    Divider()
                    DiffBodyView(
                        touch: touch,
                        bodyText: ApplyPatchParser.resolveBody(for: touch, nodes: graph.nodes)
                    )
                }
            } else {
                ContentUnavailableView(
                    "Select a touch",
                    systemImage: "doc.text.magnifyingglass",
                    description: Text("Pick a file change on the left to see the patch hunks.")
                )
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func diffHeader(_ touch: DiskTouch) -> some View {
        HStack(spacing: 10) {
            opBadge(touch.op)
            VStack(alignment: .leading, spacing: 2) {
                Text(touch.path)
                    .font(.subheadline.monospaced())
                    .lineLimit(2)
                    .textSelection(.enabled)
                HStack(spacing: 8) {
                    Text(touch.opLabel)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(touch.nodeId)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                    if let ts = touch.ts {
                        Text(ts)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
            }
            Spacer()
            Button {
                _ = TerminalLauncher.revealProjectPath(touch.path, projectCwd: projectCwd)
            } label: {
                Label("Reveal", systemImage: "folder")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Reveal file in Finder")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func shortTime(_ iso: String) -> String {
        // 2026-01-01T00:00:10Z → 00:00
        if iso.count >= 16 {
            let start = iso.index(iso.startIndex, offsetBy: 11)
            let end = iso.index(start, offsetBy: 5, limitedBy: iso.endIndex) ?? iso.endIndex
            return String(iso[start..<end])
        }
        return iso
    }
}

// MARK: - Diff body

private struct DiffBodyView: View {
    let touch: DiskTouch
    let bodyText: String

    private var lines: [ApplyPatchParser.DiffLine] {
        ApplyPatchParser.diffLines(from: bodyText, op: touch.op)
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(lines) { line in
                    Text(line.text.isEmpty ? " " : line.text)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(foreground(for: line.kind))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 1)
                        .background(background(for: line.kind))
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
        }
    }

    private func foreground(for kind: ApplyPatchParser.DiffLine.Kind) -> Color {
        switch kind {
        case .add: return Color(red: 0.55, green: 0.95, blue: 0.65)
        case .remove: return Color(red: 1.0, green: 0.55, blue: 0.55)
        case .header: return Color.accentColor
        case .meta: return .secondary
        case .context: return .primary.opacity(0.85)
        }
    }

    private func background(for kind: ApplyPatchParser.DiffLine.Kind) -> Color {
        switch kind {
        case .add: return Color.green.opacity(0.12)
        case .remove: return Color.red.opacity(0.12)
        case .header: return Color.accentColor.opacity(0.08)
        case .meta: return Color.clear
        case .context: return Color.clear
        }
    }
}
