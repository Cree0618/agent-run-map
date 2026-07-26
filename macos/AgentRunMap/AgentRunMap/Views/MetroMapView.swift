import SwiftUI

struct MetroMapView: View {
    let graph: RunGraphPayload
    @Binding var selectedNodeID: String?
    var titleOverrides: [String: String] = [:]
    /// Dim stations not on the failure/recovery path.
    var highlightFailures: Bool = false
    var failureHighlightIDs: Set<String> = []
    /// Stretch spine gaps by wall-clock time.
    var timeScaledLayout: Bool = true
    /// A new value scrolls the selected station into view.
    var focusRequestID: UUID?

    @State private var hoveredStationID: String?
    /// When true, session clock shows total duration; when false, start/end clocks.
    /// Persisted so users can prefer a duration-only readout.
    @AppStorage("MetroShowSessionDuration") private var showSessionDuration = true

    private var layout: MetroGraphLayout {
        MetroGraphBuilder().build(
            from: graph,
            titleOverrides: titleOverrides,
            timeScaled: timeScaledLayout
        )
    }

    private var failureModeActive: Bool {
        highlightFailures && !failureHighlightIDs.isEmpty
    }

    var body: some View {
        let layout = layout
        ScrollViewReader { scrollProxy in
            ScrollView([.horizontal, .vertical]) {
                ZStack(alignment: .topLeading) {
                    // Board: tinted paper, blueprint dot grid, hairline edge + soft shadow
                    MetroBoardBackground(size: layout.canvasSize)

                    // Routes use the same coordinate space as station.position
                    // (origin top-leading of this ZStack).
                    MetroRoutesCanvas(
                        layout: layout,
                        dimmed: failureModeActive,
                        highlightNodeIDs: failureHighlightIDs
                    )
                    .frame(width: layout.canvasSize.width, height: layout.canvasSize.height)
                    .allowsHitTesting(false)

                    chromeLabels(layout: layout)

                    // Scroll to these fixed points, not to the station buttons. The buttons
                    // use visual offsets, which do not give ScrollViewReader a stable target.
                    ForEach(layout.stations) { station in
                        Color.clear
                            .frame(width: 1, height: 1)
                            .position(station.position)
                            .id("metro-focus:\(station.id)")
                            .allowsHitTesting(false)
                    }

                    ForEach(layout.stations) { station in
                        let dimmed = failureModeActive && !failureHighlightIDs.contains(station.nodeID)
                        MetroStationButton(
                            station: station,
                            isSelected: selectedNodeID == station.nodeID,
                            isHovered: hoveredStationID == station.id
                        ) {
                            selectedNodeID = station.nodeID
                        }
                        .contextMenu {
                            if let node = graph.nodes.first(where: { $0.id == station.nodeID }) {
                                agencyContextMenu(for: node)
                            }
                        }
                        .opacity(dimmed ? 0.22 : 1)
                        .saturation(dimmed ? 0.35 : 1)
                        // Anchor: marker *center* == station.position (same as route endpoints)
                        .offset(
                            x: station.position.x - MetroStationButton.markerCenterX(for: station.labelSide),
                            y: station.position.y - MetroStationButton.markerCenterY
                        )
                        .zIndex(zIndex(for: station) + (dimmed ? 0 : 5))
                        .onHover { hovering in
                            if hovering {
                                hoveredStationID = station.id
                            } else if hoveredStationID == station.id {
                                hoveredStationID = nil
                            }
                        }
                    }
                }
                .frame(width: layout.canvasSize.width, height: layout.canvasSize.height, alignment: .topLeading)
                .padding(28)
            }
            .task(id: focusRequestID) {
                guard focusRequestID != nil else { return }
                let failedStation = layout.stations.first {
                    $0.kind == .failed && $0.nodeID == selectedNodeID
                } ?? layout.stations.first {
                    $0.kind == .failed
                }
                guard let failedStation else { return }
                await Task.yield()
                withAnimation(.easeInOut(duration: 0.25)) {
                    scrollProxy.scrollTo(
                        "metro-focus:\(failedStation.id)",
                        anchor: .center
                    )
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func zIndex(for station: MetroStation) -> Double {
        var z = 10.0
        if case .activity = station.kind { z = 20 }
        if station.kind == .failed || station.kind == .subagent { z = 20 }
        if selectedNodeID == station.nodeID { z += 30 }
        if hoveredStationID == station.id { z += 40 }
        return z
    }

    @ViewBuilder
    private func chromeLabels(layout: MetroGraphLayout) -> some View {
        ZStack(alignment: .topLeading) {
            Group {
                // Legend — floating frosted card, single row
                HStack(spacing: 12) {
                    legendDot(color: .primary, label: "Goal / end", filled: true)
                    legendDot(color: .primary.opacity(0.85), label: "Turn", filled: false)
                    legendDot(color: ActivityPhase.explore.metroColor, label: "Explore", filled: false)
                    legendDot(color: ActivityPhase.edit.metroColor, label: "Edit", filled: false)
                    legendDot(color: ActivityPhase.verify.metroColor, label: "Verify", filled: false)
                    legendDot(color: ActivityPhase.command.metroColor, label: "Command", filled: false)
                    legendDot(color: .purple, label: "Subagent", filled: false)
                    legendDot(color: .red, label: "Failed", filled: false)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.10), radius: 6, y: 2)
                .offset(x: layout.mainX - 230, y: layout.canvasSize.height - 56)
            }
            .allowsHitTesting(false)

            // Session clock centered on the main spine.
            // `position` anchors the view's center (not top-leading), so width changes stay aligned.
            sessionTimeBadge(layout: layout)
                .fixedSize()
                .position(x: layout.mainX, y: 74)
        }
        // Match canvas so offsets/position align with legend chrome.
        .frame(width: layout.canvasSize.width, height: layout.canvasSize.height, alignment: .topLeading)
    }

    /// Clock chip on the main spine: total duration by default; click for start/end clocks.
    private func sessionTimeBadge(layout: MetroGraphLayout) -> some View {
        let label: String = {
            if showSessionDuration {
                let d = layout.durationLabel
                return d.isEmpty ? "—" : d
            }
            return "start: \(layout.startLabel)   end: \(layout.endLabel)"
        }()

        return Button {
            showSessionDuration.toggle()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "clock")
                    .font(.system(size: 10, weight: .medium))
                Text(label)
                    .font(.callout.monospacedDigit())
                    .lineLimit(1)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.9), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(
            showSessionDuration
                ? "Show start and end times"
                : "Show total duration"
        )
        .accessibilityLabel(
            showSessionDuration
                ? "Session duration \(label)"
                : "Session from \(layout.startLabel) to \(layout.endLabel)"
        )
        .accessibilityHint("Click to toggle duration and start/end times")
    }

    private func legendDot(color: Color, label: String, filled: Bool) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(filled ? color : Color.clear)
                .overlay(Circle().strokeBorder(color, lineWidth: 2))
                .frame(width: 10, height: 10)
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Board background

/// Rounded "paper" the map sits on: base fill, blueprint dot grid, hairline edge.
private struct MetroBoardBackground: View {
    let size: CGSize

    var body: some View {
        Canvas { context, _ in
            let spacing: CGFloat = 30
            let radius: CGFloat = 1.1
            let paint = Color.primary.opacity(0.05)
            var x = spacing
            while x < size.width {
                var y = spacing
                while y < size.height {
                    let rect = CGRect(
                        x: x - radius, y: y - radius,
                        width: radius * 2, height: radius * 2
                    )
                    context.fill(Path(ellipseIn: rect), with: .color(paint))
                    y += spacing
                }
                x += spacing
            }
        }
        .frame(width: size.width, height: size.height)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.10), radius: 10, y: 4)
        .allowsHitTesting(false)
    }
}

// MARK: - Kind colors

private extension ActivityPhase {
    var metroColor: Color {
        switch self {
        case .explore: return Color.blue.opacity(0.9)
        case .edit: return Color.orange.opacity(0.9)
        case .verify: return Color.green.opacity(0.85)
        case .command: return Color.teal.opacity(0.9)
        case .cluster: return Color.indigo.opacity(0.85)
        case .other: return Color.blue.opacity(0.7)
        }
    }

    var symbolName: String {
        switch self {
        case .explore: return "magnifyingglass"
        case .edit: return "pencil"
        case .verify: return "checkmark.shield"
        case .command: return "terminal"
        case .cluster: return "square.stack.3d.up"
        case .other: return "circle"
        }
    }
}

// MARK: - Routes (non-interactive)

private struct MetroRoutesCanvas: View {
    let layout: MetroGraphLayout
    var dimmed: Bool = false
    var highlightNodeIDs: Set<String> = []

    var body: some View {
        Canvas { context, _ in
            for route in layout.routes where route.kind != .main {
                strokeRoute(route, in: &context, emphasis: routeEmphasis(route))
            }
            for route in layout.routes where route.kind == .main {
                strokeRoute(route, in: &context, emphasis: dimmed ? 0.35 : 1)
            }

            if let main = layout.routes.first(where: { $0.kind == .main }),
               main.points.count > 1
            {
                // Keep the direction chevron between stations, not under a disc.
                let a = main.points[0]
                let b = main.points[1]
                let y = min(a.y + 88, (a.y + b.y) / 2)
                var arrow = Path()
                arrow.move(to: CGPoint(x: layout.mainX - 7, y: y - 6))
                arrow.addLine(to: CGPoint(x: layout.mainX, y: y + 4))
                arrow.addLine(to: CGPoint(x: layout.mainX + 7, y: y - 6))
                context.stroke(
                    arrow,
                    with: .color(color(for: main.kind).opacity(dimmed ? 0.35 : 1)),
                    style: StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round)
                )
            }
        }
        .allowsHitTesting(false)
    }

    private func routeEmphasis(_ route: MetroRoute) -> Double {
        guard dimmed else { return 1 }
        // Keep failed routes bright; keep activity if it ends near a highlighted station.
        if case .failed = route.kind { return 1 }
        if let last = route.points.last,
           let station = layout.stations.first(where: {
               hypot($0.position.x - last.x, $0.position.y - last.y) < 1.5
           }),
           highlightNodeIDs.contains(station.nodeID)
        {
            return 1
        }
        return 0.2
    }

    private func strokeRoute(_ route: MetroRoute, in context: inout GraphicsContext, emphasis: Double) {
        let points = route.points
        guard points.count >= 2 else { return }

        let width: CGFloat
        switch route.kind {
        case .main: width = 11
        case .subagent: width = 4.5
        case .failed: width = 4
        case .activity: width = 4
        }
        let isFailed: Bool
        if case .failed = route.kind { isFailed = true } else { isFailed = false }

        let style = StrokeStyle(
            lineWidth: width,
            lineCap: .round,
            lineJoin: .round,
            dash: isFailed ? [7, 6] : []
        )
        let paint = color(for: route.kind).opacity(emphasis)

        // Draw segment-by-segment, stopping at each station ring so strokes
        // never run through icons inside hollow markers.
        for i in 0..<(points.count - 1) {
            let a = points[i]
            let b = points[i + 1]
            let startInset = stationInset(at: a, lineWidth: width)
            let endInset = stationInset(at: b, lineWidth: width)
            guard let (start, end) = Self.insetSegment(
                from: a,
                to: b,
                startInset: startInset,
                endInset: endInset
            ) else { continue }

            var path = Path()
            path.move(to: start)
            path.addLine(to: end)

            // Soft halo under the main line gives the spine a sense of depth.
            if case .main = route.kind {
                context.stroke(
                    path,
                    with: .color(Color.primary.opacity(0.07 * emphasis)),
                    style: StrokeStyle(
                        lineWidth: width + 6,
                        lineCap: .round,
                        lineJoin: .round
                    )
                )
            }
            context.stroke(path, with: .color(paint), style: style)
        }
    }

    /// How far to stop short of a layout point if a station sits there.
    private func stationInset(at point: CGPoint, lineWidth: CGFloat) -> CGFloat {
        guard let station = station(at: point) else { return 0 }
        // Outer radius of the drawn disc + half stroke so the round cap
        // meets the ring instead of bleeding into it.
        return Self.markerRadius(for: station.kind) + lineWidth / 2 + 1
    }

    private func station(at point: CGPoint) -> MetroStation? {
        layout.stations.first {
            hypot($0.position.x - point.x, $0.position.y - point.y) < 1.5
        }
    }

    /// Radius of the visible station disc (matches `MetroStationButton.marker`).
    private static func markerRadius(for kind: MetroStationKind) -> CGFloat {
        switch kind {
        case .goal, .outcome: return 14
        case .turn: return 12
        case .activity: return 11 // 22pt disc
        case .subagent: return 12
        case .pivot: return 15
        case .failed: return 12
        }
    }

    /// Shorten a segment at both ends. Returns nil if insets consume the segment.
    private static func insetSegment(
        from a: CGPoint,
        to b: CGPoint,
        startInset: CGFloat,
        endInset: CGFloat
    ) -> (CGPoint, CGPoint)? {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let length = hypot(dx, dy)
        guard length > 0.5 else { return nil }
        if startInset + endInset >= length - 0.5 { return nil }

        let ux = dx / length
        let uy = dy / length
        let start = CGPoint(x: a.x + ux * startInset, y: a.y + uy * startInset)
        let end = CGPoint(x: b.x - ux * endInset, y: b.y - uy * endInset)
        return (start, end)
    }

    private func color(for kind: MetroRouteKind) -> Color {
        switch kind {
        case .main: return Color(nsColor: .secondaryLabelColor)
        case .failed: return Color.red.opacity(0.75)
        case .subagent: return Color.purple.opacity(0.8)
        case .activity(let phase): return phase.metroColor.opacity(0.65)
        }
    }
}

// MARK: - Station control

/// Layout box with the **marker circle center** at a known local point.
/// Parent offsets so that local point == `station.position` (route endpoint).
private struct MetroStationButton: View {
    let station: MetroStation
    let isSelected: Bool
    let isHovered: Bool
    let action: () -> Void

    static let markerSize: CGFloat = 44
    static let labelWidth: CGFloat = 168
    /// Extra gap so the plate sits clear of the route stroke.
    static let gap: CGFloat = 14
    /// Fixed row height so vertical centering of the label never moves the marker.
    static let rowHeight: CGFloat = 52

    /// Local X of marker center inside this view (top-leading origin).
    static func markerCenterX(for side: MetroLabelSide) -> CGFloat {
        switch side {
        case .left:
            // [label][gap][marker] — marker is on the right
            return labelWidth + gap + markerSize / 2
        case .right:
            // [marker][gap][label] — marker is on the left
            return markerSize / 2
        }
    }

    /// Local Y of marker center (vertically centered in the fixed row).
    static var markerCenterY: CGFloat { rowHeight / 2 }

    private var totalWidth: CGFloat {
        Self.markerSize + Self.gap + Self.labelWidth
    }

    var body: some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: Self.gap) {
                if station.labelSide == .left {
                    labelPlate
                }
                marker
                if station.labelSide == .right {
                    labelPlate
                }
            }
            // Critical: fixed height == marker row so HStack cannot shift the circle
            // when the text block is taller/shorter than the disc.
            .frame(width: totalWidth, height: Self.rowHeight, alignment: .leading)
        }
        .buttonStyle(MetroStationButtonStyle(isSelected: isSelected, isHovered: isHovered))
        .help(station.title)
        .accessibilityLabel(station.title)
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(isSelected ? "Selected" : "")
    }

    /// Station name on a plate so text never sits on the route stroke.
    private var labelPlate: some View {
        let align: HorizontalAlignment = station.labelSide == .left ? .trailing : .leading
        let textAlign: TextAlignment = station.labelSide == .left ? .trailing : .leading

        return VStack(alignment: align, spacing: 3) {
            Text(station.title)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(titleColor)
                .multilineTextAlignment(textAlign)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            if let subtitle = station.subtitle {
                Text(subtitle)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(subtitleColor)
                    .lineLimit(1)
            }
            if let badge = station.activityBadge {
                Text(badge)
                    .font(.system(size: 9, weight: .medium).monospaced())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.secondary.opacity(0.10), in: Capsule())
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: station.labelSide == .left ? .trailing : .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.98))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(accent.opacity(0.30), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.10), radius: 3, y: 1.5)
        .frame(width: Self.labelWidth, height: Self.rowHeight, alignment: station.labelSide == .left ? .trailing : .leading)
    }

    private var titleColor: Color {
        switch station.kind {
        case .failed: return .red.opacity(0.95)
        case .subagent: return .purple.opacity(0.95)
        case .activity: return .primary.opacity(0.95)
        default: return .primary
        }
    }

    private var subtitleColor: Color {
        switch station.kind {
        case .failed: return .red.opacity(0.75)
        case .subagent: return .purple.opacity(0.75)
        case .activity(let phase): return phase.metroColor.opacity(0.95)
        default: return .secondary
        }
    }

    private var accent: Color {
        switch station.kind {
        case .goal, .outcome: return .primary
        case .subagent: return .purple
        case .failed: return .red
        case .activity(let phase): return phase.metroColor
        case .pivot: return Color.orange.opacity(0.9)
        case .turn: return Color.primary.opacity(0.85)
        }
    }

    private var marker: some View {
        ZStack {
            // Selection halo — soft glow that springs in behind the disc
            Circle()
                .fill(Color.accentColor.opacity(0.25))
                .frame(width: 38, height: 38)
                .blur(radius: 4)
                .opacity(isSelected ? 1 : 0)
                .scaleEffect(isSelected ? 1 : 0.6)

            if isSelected {
                Circle()
                    .strokeBorder(Color.accentColor, lineWidth: 3)
                    .frame(width: 40, height: 40)
            } else if isHovered {
                Circle()
                    .strokeBorder(Color.accentColor.opacity(0.45), lineWidth: 2)
                    .frame(width: 40, height: 40)
            }

            // All disc variants are centered inside the fixed markerSize box.
            switch station.kind {
            case .goal, .outcome:
                Circle()
                    .fill(accent)
                    .frame(width: 28, height: 28)
            case .turn:
                Circle()
                    .fill(Color(nsColor: .controlBackgroundColor))
                    .overlay(Circle().strokeBorder(accent, lineWidth: 4.5))
                    .frame(width: 24, height: 24)
            case .activity(let phase):
                ZStack {
                    Circle()
                        .fill(phase.metroColor.opacity(0.18))
                    Circle()
                        .strokeBorder(phase.metroColor, lineWidth: 2.5)
                    Image(systemName: phase.symbolName)
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(phase.metroColor)
                }
                .frame(width: 22, height: 22)
            case .subagent:
                ZStack {
                    Circle()
                        .fill(Color.purple.opacity(0.15))
                    Circle()
                        .strokeBorder(Color.purple, lineWidth: 3)
                    Image(systemName: "person.2")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(Color.purple)
                }
                .frame(width: 24, height: 24)
            case .pivot:
                Circle()
                    .fill(Color(nsColor: .controlBackgroundColor))
                    .overlay(Circle().strokeBorder(accent, lineWidth: 4.5))
                    .overlay(Circle().strokeBorder(accent, lineWidth: 2).padding(6))
                    .frame(width: 30, height: 30)
            case .failed:
                ZStack {
                    Circle()
                        .fill(Color.red.opacity(0.12))
                    Circle()
                        .strokeBorder(Color.red, lineWidth: 3)
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.red)
                }
                .frame(width: 24, height: 24)
            }
        }
        .frame(width: Self.markerSize, height: Self.markerSize)
        .shadow(color: .black.opacity(0.14), radius: 2.5, y: 1.5)
        .animation(.spring(response: 0.28, dampingFraction: 0.7), value: isSelected)
        .animation(.easeOut(duration: 0.15), value: isHovered)
    }
}

/// No extra padding that would shift the marker relative to the layout box.
private struct MetroStationButtonStyle: ButtonStyle {
    let isSelected: Bool
    let isHovered: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.9 : 1)
            // Hit target = exact label bounds (no extra padding)
            .contentShape(Rectangle())
            // Soft highlight behind the whole control without fighting the plate.
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.accentColor.opacity(isSelected ? 0.10 : (isHovered || configuration.isPressed ? 0.06 : 0)))
            )
    }
}
