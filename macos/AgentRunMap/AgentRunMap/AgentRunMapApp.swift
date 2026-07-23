import AppKit
import SwiftUI

/// Chrome/Terminal-style content zoom for the Run Map window (⌘=/⌘-/⌘0).
enum AppContentZoom {
    static let storageKey = "AppContentZoom"
    static let `default`: Double = 1.0
    static let min: Double = 0.75
    static let max: Double = 1.75
    static let step: Double = 0.1

    static func clamped(_ value: Double) -> Double {
        let stepped = (value / step).rounded() * step
        return Swift.min(max, Swift.max(min, stepped))
    }

    static func percentLabel(_ value: Double) -> String {
        "\(Int((value * 100).rounded()))%"
    }
}

@main
struct AgentRunMapApp: App {
    @StateObject private var appModel = AppModel()
    @AppStorage(AppContentZoom.storageKey) private var contentZoom = AppContentZoom.default

    var body: some Scene {
        // Keep the main window first so launching the app shows useful UI.
        // Closing it leaves the menu-bar browser running.
        Window("Run Map", id: "run-map") {
            RunMapView()
                .environmentObject(appModel)
                .modifier(ContentZoomModifier(zoom: contentZoom))
        }
        // Wide enough for map + a narrow inspector (~22–24% ≈ 242–286pt)
        .defaultSize(width: 1180, height: 720)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("Zoom") {
                Button("Zoom In") {
                    contentZoom = AppContentZoom.clamped(contentZoom + AppContentZoom.step)
                }
                // ⌘+ (Chrome/Terminal). Also accept ⌘= via the modifier below.
                .keyboardShortcut("+", modifiers: .command)
                .disabled(contentZoom >= AppContentZoom.max - 0.001)

                Button("Zoom Out") {
                    contentZoom = AppContentZoom.clamped(contentZoom - AppContentZoom.step)
                }
                .keyboardShortcut("-", modifiers: .command)
                .disabled(contentZoom <= AppContentZoom.min + 0.001)

                Button("Actual Size") {
                    contentZoom = AppContentZoom.default
                }
                .keyboardShortcut("0", modifiers: .command)
                .disabled(abs(contentZoom - AppContentZoom.default) < 0.001)

                Divider()

                Text("Current size: \(AppContentZoom.percentLabel(contentZoom))")
            }
        }

        MenuBarExtra("Agent Run Map", systemImage: "point.3.connected.trianglepath.dotted") {
            MenuBarPopoverView()
                .environmentObject(appModel)
                .frame(width: 380, height: 460)
        }
        .menuBarExtraStyle(.window)

        Settings {
            TerminalSettingsView()
        }
    }
}

/// Scales window content like browser page zoom while keeping layout hit-testing correct.
private struct ContentZoomModifier: ViewModifier {
    let zoom: Double
    @AppStorage(AppContentZoom.storageKey) private var contentZoom = AppContentZoom.default

    func body(content: Content) -> some View {
        let z = CGFloat(AppContentZoom.clamped(zoom))
        GeometryReader { proxy in
            content
                .frame(
                    width: proxy.size.width / z,
                    height: proxy.size.height / z,
                    alignment: .topLeading
                )
                .scaleEffect(z, anchor: .topLeading)
        }
        // Expose zoom so nested views can adapt if needed later.
        .environment(\.appContentZoom, z)
        // Chrome also binds ⌘= (same key as + without Shift) for zoom in.
        .background(CommandEqualsZoomMonitor {
            contentZoom = AppContentZoom.clamped(contentZoom + AppContentZoom.step)
        })
    }
}

/// Local key monitor for ⌘= so Zoom In works without holding Shift.
private struct CommandEqualsZoomMonitor: NSViewRepresentable {
    let onZoomIn: () -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.onZoomIn = onZoomIn
        context.coordinator.install()
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.onZoomIn = onZoomIn
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.remove()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator {
        var onZoomIn: (() -> Void)?
        private var monitor: Any?

        func install() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self else { return event }
                let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                // ⌘= without Shift; ⌘+ is already handled by the menu shortcut.
                guard flags.contains(.command),
                      !flags.contains(.shift),
                      !flags.contains(.option),
                      !flags.contains(.control),
                      event.charactersIgnoringModifiers == "="
                else { return event }
                self.onZoomIn?()
                return nil
            }
        }

        func remove() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        deinit {
            remove()
        }
    }
}

private struct AppContentZoomKey: EnvironmentKey {
    static let defaultValue: CGFloat = 1
}

extension EnvironmentValues {
    var appContentZoom: CGFloat {
        get { self[AppContentZoomKey.self] }
        set { self[AppContentZoomKey.self] = newValue }
    }
}

private struct TerminalSettingsView: View {
    @AppStorage(TerminalLauncher.preferenceKey) private var preferenceRaw =
        TerminalPreference.automatic.rawValue
    @AppStorage(TerminalLauncher.customApplicationPathKey) private var customApplicationPath = ""
    @AppStorage(AppContentZoom.storageKey) private var contentZoom = AppContentZoom.default

    private var preference: Binding<TerminalPreference> {
        Binding(
            get: { TerminalPreference(rawValue: preferenceRaw) ?? .automatic },
            set: { preferenceRaw = $0.rawValue }
        )
    }

    private var selected: TerminalPreference {
        TerminalPreference(rawValue: preferenceRaw) ?? .automatic
    }

    /// Binding that always stores a clamped, stepped zoom value.
    private var contentZoomBinding: Binding<Double> {
        Binding(
            get: { AppContentZoom.clamped(contentZoom) },
            set: { contentZoom = AppContentZoom.clamped($0) }
        )
    }

    var body: some View {
        Form {
            Section("Display") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Font size")
                        Spacer()
                        Text(AppContentZoom.percentLabel(contentZoomBinding.wrappedValue))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }

                    HStack(spacing: 10) {
                        Button {
                            contentZoom = AppContentZoom.clamped(contentZoom - AppContentZoom.step)
                        } label: {
                            Image(systemName: "textformat.size.smaller")
                        }
                        .buttonStyle(.borderless)
                        .help("Decrease font size")
                        .disabled(contentZoom <= AppContentZoom.min + 0.001)

                        Slider(
                            value: contentZoomBinding,
                            in: AppContentZoom.min ... AppContentZoom.max,
                            step: AppContentZoom.step
                        )
                        .accessibilityLabel("Font size")

                        Button {
                            contentZoom = AppContentZoom.clamped(contentZoom + AppContentZoom.step)
                        } label: {
                            Image(systemName: "textformat.size.larger")
                        }
                        .buttonStyle(.borderless)
                        .help("Increase font size")
                        .disabled(contentZoom >= AppContentZoom.max - 0.001)
                    }

                    HStack {
                        Text("A")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("A")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 4)
                    .accessibilityHidden(true)

                    HStack {
                        Text("Applies to the Run Map window. Keyboard: ⌘+ / ⌘− / ⌘0.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Reset") {
                            contentZoom = AppContentZoom.default
                        }
                        .disabled(abs(contentZoom - AppContentZoom.default) < 0.001)
                    }
                }
            }

            Section("Agent launches") {
                Picker("Terminal", selection: preference) {
                    ForEach(TerminalPreference.allCases) { option in
                        HStack {
                            Label(option.displayName, systemImage: option.systemImage)
                            if !TerminalLauncher.isAvailable(option),
                               option == .kitty
                            {
                                Text("Not installed")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .tag(option)
                    }
                }

                if selected == .customApplication {
                    HStack {
                        TextField("/Applications/YourTerminal.app", text: $customApplicationPath)
                            .textFieldStyle(.roundedBorder)
                        Button("Choose…") { chooseCustomApplication() }
                    }
                    Text("The application must support opening executable .command files.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                HStack(spacing: 12) {
                    Image(systemName: selected.systemImage)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 36, height: 36)
                        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(selected == .automatic ? "Automatic currently uses" : "Agent actions will open")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(TerminalLauncher.resolvedDisplayName(for: selected))
                            .font(.body.weight(.semibold))
                    }
                }
            }

            Section {
                Text("Automatic uses Kitty when it is running and available; otherwise it uses Terminal.app. Your selection applies to Resume, Fork, and Fork from here.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func chooseCustomApplication() {
        let panel = NSOpenPanel()
        panel.title = "Choose terminal application"
        panel.prompt = "Choose"
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.applicationBundle]
        if panel.runModal() == .OK, let url = panel.url {
            customApplicationPath = url.path
        }
    }
}
