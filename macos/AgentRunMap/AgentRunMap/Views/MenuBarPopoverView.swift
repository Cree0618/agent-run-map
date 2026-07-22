import AppKit
import SwiftUI

struct MenuBarPopoverView: View {
    @EnvironmentObject private var appModel: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            sessionList
            Divider()
            footer
        }
        .task {
            appModel.startSessionListMonitoring()
            if appModel.sessions.isEmpty {
                await appModel.refreshSessions()
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            // App mark — metro glyph on an accent gradient tile
            Image(systemName: "tram.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 32, height: 32)
                .background(
                    LinearGradient(
                        colors: [Color.accentColor, Color.accentColor.opacity(0.72)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                )
                .shadow(color: Color.accentColor.opacity(0.35), radius: 4, y: 2)

            VStack(alignment: .leading, spacing: 1) {
                Text("Agent Run Map")
                    .font(.headline)
                Text("Codex sessions")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                Task { await appModel.refreshSessions() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 26)
                    .background(Color.secondary.opacity(0.10), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(appModel.isSessionListBusy)
            .help("Refresh session list")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var sessionList: some View {
        if appModel.isLoadingList && appModel.sessions.isEmpty {
            ProgressView("Scanning ~/.codex/sessions…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
        } else if let err = appModel.listError {
            VStack(alignment: .leading, spacing: 8) {
                Label("Could not load sessions", systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.orange)
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Text("Script: \(appModel.scriptPathDescription)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .textSelection(.enabled)
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else if appModel.sessions.isEmpty {
            ContentUnavailableView(
                "No Codex sessions",
                systemImage: "tray",
                description: Text("Run a Codex agent, then refresh.")
            )
        } else {
            List(appModel.sessions) { session in
                Button {
                    Task {
                        openMapWindow()
                        await appModel.openSession(session)
                    }
                } label: {
                    SessionRowView(
                        session: session,
                        displayTitle: appModel.listLabel(for: session),
                        isLive: appModel.isSessionLive(session)
                    )
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button("Open map") {
                        Task {
                            openMapWindow()
                            await appModel.openSession(session)
                        }
                    }
                    Divider()
                    Button("Resume in Terminal") {
                        appModel.resumeSessionSummary(session)
                    }
                    .disabled(session.sessionId == nil || session.sessionId?.isEmpty == true)
                    Button("Fork in Terminal") {
                        appModel.forkSessionSummary(session)
                    }
                    .disabled(session.sessionId == nil || session.sessionId?.isEmpty == true)
                    Divider()
                    Button("Reveal rollout in Finder") {
                        appModel.revealSessionSummary(session)
                    }
                }
            }
            .listStyle(.inset)
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Text("\(appModel.sessions.count)")
                .font(.caption2.weight(.semibold).monospacedDigit())
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.secondary.opacity(0.10), in: Capsule())
            Text("recent")
                .font(.caption2)
                .foregroundStyle(.tertiary)
            if appModel.canLoadMoreSessions {
                Button {
                    Task { await appModel.loadMoreSessions() }
                } label: {
                    if appModel.isLoadingMoreSessions {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text("Load more")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(appModel.isSessionListBusy)
                .help("Load 50 older sessions")
            }
            if let error = appModel.loadMoreSessionsError {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .help(error)
            }
            Spacer()
            SettingsLink {
                Image(systemName: "gearshape")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Settings")
            Button {
                openMapWindow()
            } label: {
                Label("Open map window", systemImage: "macwindow")
                    .font(.caption.weight(.medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(.bar)
    }

    /// Menu-bar extras do not automatically activate the app when they open a
    /// separate scene, so explicitly bring the map window to the foreground.
    private func openMapWindow() {
        openWindow(id: "run-map")
        NSApp.activate(ignoringOtherApps: true)
    }
}

struct SessionRowView: View {
    let session: SessionSummary
    /// Precomputed one-line title (with fork numbers when titles collide).
    var displayTitle: String
    var isLive = false

    private var titleParts: (title: String, duplicateNumber: String?) {
        guard let range = displayTitle.range(
            of: #"\s+\((\d+)\)$"#,
            options: .regularExpression
        ) else {
            return (displayTitle, nil)
        }
        let number = displayTitle[range].filter { $0.isNumber }
        let title = displayTitle[..<range.lowerBound]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (title, number.isEmpty ? nil : String(number))
    }

    private var sessionContext: String {
        let timestamp = session.modified.formatted(
            .dateTime.month(.abbreviated).day().hour().minute()
        )
        return "\(session.projectName) · \(timestamp)"
    }

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(titleParts.title)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Text(sessionContext)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if isLive {
                Circle()
                    .fill(Color.green)
                    .frame(width: 7, height: 7)
                    .shadow(color: Color.green.opacity(0.65), radius: 3)
                    .help("Session in progress · updating live")
            }

            if session.isSubagent {
                Text("SUB")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.purple)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .background(Color.purple.opacity(0.12), in: Capsule())
                    .layoutPriority(1)
                    .help("Sub-agent session")
            }

            if let duplicateNumber = titleParts.duplicateNumber {
                Text("#\(duplicateNumber)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.12), in: Capsule())
                    .layoutPriority(1)
                    .help("Session \(duplicateNumber) with this title")
            }

            // Refresh once a minute so age stays useful without ticking seconds.
            TimelineView(.periodic(from: .now, by: 60)) { context in
                Text(SessionAgeFormatting.string(from: session.modified, now: context.date))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .layoutPriority(1)
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(displayTitle), \(sessionContext)")
        .help(session.cwd ?? session.path)
    }
}

/// Compact session age: minutes / hours / days — never seconds.
enum SessionAgeFormatting {
    private static let formatter: DateComponentsFormatter = {
        let f = DateComponentsFormatter()
        f.allowedUnits = [.year, .month, .weekOfMonth, .day, .hour, .minute]
        f.maximumUnitCount = 1
        f.unitsStyle = .abbreviated
        f.collapsesLargestUnit = true
        return f
    }()

    static func string(from date: Date, now: Date = .now) -> String {
        let elapsed = now.timeIntervalSince(date)
        if elapsed < 60 {
            return "just now"
        }
        if let s = formatter.string(from: date, to: now), !s.isEmpty {
            return s
        }
        return "just now"
    }
}
