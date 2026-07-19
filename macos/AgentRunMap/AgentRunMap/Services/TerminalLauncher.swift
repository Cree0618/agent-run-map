import AppKit
import Foundation

enum TerminalLauncherError: LocalizedError {
    case emptyCommand
    case openFailed(String)
    case pathMissing(String)
    case terminalUnavailable(String)
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .emptyCommand:
            return "No command to run in a terminal."
        case .openFailed(let detail):
            return """
            Could not open the preferred terminal: \(detail)

            Copy the command from “More → Copy resume/fork command” and paste it into a terminal, or choose another terminal in Settings.
            """
        case .pathMissing(let path):
            return "Path not found: \(path)"
        case .terminalUnavailable(let detail):
            return "Preferred terminal is unavailable: \(detail)"
        case .writeFailed(let detail):
            return "Could not write a temporary launch script: \(detail)"
        }
    }
}

enum TerminalPreference: String, CaseIterable, Identifiable {
    case automatic
    case terminal
    case kitty
    case defaultHandler
    case customApplication

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .automatic: return "Automatic"
        case .terminal: return "Terminal.app"
        case .kitty: return "Kitty"
        case .defaultHandler: return "Default shell-script app"
        case .customApplication: return "Custom application"
        }
    }

    var systemImage: String {
        switch self {
        case .automatic: return "wand.and.stars"
        case .terminal: return "terminal"
        case .kitty: return "cat.fill"
        case .defaultHandler: return "doc.badge.gearshape"
        case .customApplication: return "app.dashed"
        }
    }
}

/// Opens Apple Terminal with a shell command, and Finder helpers.
///
/// Prefer a temporary `.command` script + `/usr/bin/open` over Apple Events.
/// Scripting Terminal with `NSAppleScript` requires Automation permission and
/// often fails with “Not authorized to send Apple events to Terminal”.
enum TerminalLauncher {
    static let preferenceKey = "PreferredTerminal"
    static let customApplicationPathKey = "CustomTerminalApplicationPath"
    private static let kittyBundleIdentifier = "net.kovidgoyal.kitty"

    /// Run `command` in a new Terminal window.
    static func openTerminal(
        running command: String,
        preference: TerminalPreference? = nil
    ) throws {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TerminalLauncherError.emptyCommand }

        let selected = preference ?? savedPreference()
        switch resolvedPreference(for: selected) {
        case .kitty:
            try openViaKitty(trimmed)
        case .defaultHandler:
            try openViaCommandScript(trimmed, application: nil)
        case .customApplication:
            let path = UserDefaults.standard.string(forKey: customApplicationPathKey) ?? ""
            guard isApplication(atPath: path) else {
                throw TerminalLauncherError.terminalUnavailable(
                    "Choose an installed .app in Settings."
                )
            }
            try openViaCommandScript(trimmed, application: path)
        case .automatic, .terminal:
            try openViaAppleTerminal(trimmed)
        }
    }

    static func savedPreference(userDefaults: UserDefaults = .standard) -> TerminalPreference {
        let raw = userDefaults.string(forKey: preferenceKey) ?? ""
        return TerminalPreference(rawValue: raw) ?? .automatic
    }

    /// Resolve Automatic without treating every installed terminal as the user's favorite.
    /// A running/frontmost supported app is a useful signal; otherwise stay predictable.
    static func resolvedPreference(
        for preference: TerminalPreference,
        workspace: NSWorkspace = .shared,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> TerminalPreference {
        guard preference == .automatic else { return preference }

        let kittyIsAvailable = resolveKittyPath(workspace: workspace) != nil
        if kittyIsAvailable,
           workspace.frontmostApplication?.bundleIdentifier == kittyBundleIdentifier
        {
            return .kitty
        }
        if kittyIsAvailable,
           environment["TERM_PROGRAM"]?.localizedCaseInsensitiveContains("kitty") == true
        {
            return .kitty
        }
        if kittyIsAvailable, workspace.runningApplications.contains(where: {
            $0.bundleIdentifier == kittyBundleIdentifier && !$0.isTerminated
        }) {
            return .kitty
        }
        return .terminal
    }

    static func resolvedDisplayName(for preference: TerminalPreference) -> String {
        let resolved = resolvedPreference(for: preference)
        if resolved == .customApplication {
            let path = UserDefaults.standard.string(forKey: customApplicationPathKey) ?? ""
            return isApplication(atPath: path)
                ? URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
                : "Custom application not selected"
        }
        return resolved.displayName
    }

    static func isAvailable(_ preference: TerminalPreference) -> Bool {
        switch preference {
        case .kitty:
            return resolveKittyPath() != nil
        case .customApplication:
            return isApplication(
                atPath: UserDefaults.standard.string(forKey: customApplicationPathKey) ?? ""
            )
        default:
            return true
        }
    }

    /// Reveal a file in Finder (selects it).
    static func revealInFinder(path: String) throws {
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw TerminalLauncherError.pathMissing(path)
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// Handle a link from markdown / `Text` so local file paths don't hit Launch
    /// Services error -50 ("The application can’t be opened").
    ///
    /// Agent outcomes often contain `[file.swift](/abs/path/file.swift)` or
    /// `path:line` targets. SwiftUI's default openURL treats those as app URLs
    /// and fails; we resolve them to real files and open them with their default app.
    @discardableResult
    static func openMarkdownLink(_ url: URL, projectCwd: String? = nil) -> Bool {
        let scheme = (url.scheme ?? "").lowercased()

        if scheme == "http" || scheme == "https" || scheme == "mailto" {
            return NSWorkspace.shared.open(url)
        }

        if let path = resolveFilesystemPath(from: url, projectCwd: projectCwd) {
            return openExistingPath(path)
        }

        // Markdown is untrusted rollout content. Never dispatch custom URL
        // schemes (for example x-apple.systempreferences or app callbacks).
        return false
    }

    /// Resolve a relative or absolute project path and open it with its default app.
    @discardableResult
    static func openProjectPath(_ raw: String, projectCwd: String? = nil) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if let path = resolveFilesystemPath(string: trimmed, projectCwd: projectCwd) {
            return openExistingPath(path)
        }
        return false
    }

    /// Resolve a relative or absolute project path and select it in Finder.
    @discardableResult
    static func revealProjectPath(_ raw: String, projectCwd: String? = nil) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if let path = resolveFilesystemPath(string: trimmed, projectCwd: projectCwd) {
            return revealExistingPath(path)
        }
        return false
    }

    // MARK: - Path helpers

    private static func openExistingPath(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return false }

        // Reveal executable or package-like content instead of launching it.
        // A rollout can describe files, but it must not turn a click into code
        // execution or an installer launch.
        let riskyExtensions: Set<String> = [
            "app", "action", "command", "dmg", "pkg", "sh", "terminal",
            "tool", "workflow",
        ]
        if riskyExtensions.contains(url.pathExtension.lowercased())
            || fm.isExecutableFile(atPath: url.path)
        {
            return revealExistingPath(url.path)
        }
        return NSWorkspace.shared.open(url)
    }

    private static func revealExistingPath(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
            return true
        }
        // Parent folder is better than a -50 dialog when a link is stale.
        let parent = url.deletingLastPathComponent()
        if parent.path != url.path, fm.fileExists(atPath: parent.path) {
            NSWorkspace.shared.activateFileViewerSelecting([parent])
            return true
        }
        return false
    }

    private static func resolveFilesystemPath(from url: URL, projectCwd: String?) -> String? {
        if url.isFileURL {
            return stripSourceLocationSuffix(url.path)
        }

        let scheme = (url.scheme ?? "").lowercased()
        // Path-only links like `/Users/…/file.swift` often arrive with no scheme.
        if scheme.isEmpty || scheme == "file" {
            var candidate = url.path
            if candidate.isEmpty || candidate == "/" {
                candidate = url.absoluteString
            }
            if let decoded = candidate.removingPercentEncoding {
                candidate = decoded
            }
            // Drop a leading `//` host-style leftover from odd URL parses.
            if candidate.hasPrefix("//") {
                candidate = String(candidate.dropFirst(1))
            }
            return resolveFilesystemPath(string: candidate, projectCwd: projectCwd)
        }
        return nil
    }

    private static func resolveFilesystemPath(string raw: String, projectCwd: String?) -> String? {
        var candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Angle-bracket autolinks: </Users/foo/bar>
        if candidate.hasPrefix("<"), candidate.hasSuffix(">") {
            candidate = String(candidate.dropFirst().dropLast())
        }
        // file:// URLs pasted as plain strings
        if candidate.lowercased().hasPrefix("file:") {
            if let u = URL(string: candidate), u.isFileURL {
                candidate = u.path
            } else if let range = candidate.range(of: "://") {
                candidate = String(candidate[range.upperBound...])
            }
        }
        candidate = stripSourceLocationSuffix(candidate)
        guard !candidate.isEmpty else { return nil }

        let resolved: String
        if candidate.hasPrefix("/") {
            resolved = candidate
        } else if candidate.hasPrefix("~/") {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            resolved = (home as NSString).appendingPathComponent(String(candidate.dropFirst(2)))
        } else if let cwd = projectCwd?.trimmingCharacters(in: .whitespacesAndNewlines), !cwd.isEmpty {
            resolved = URL(fileURLWithPath: cwd).appendingPathComponent(candidate).path
        } else {
            return nil
        }

        let canonical = URL(fileURLWithPath: resolved)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
        if let cwd = projectCwd?.trimmingCharacters(in: .whitespacesAndNewlines), !cwd.isEmpty {
            let root = URL(fileURLWithPath: cwd)
                .standardizedFileURL
                .resolvingSymlinksInPath()
                .path
            guard canonical == root || canonical.hasPrefix(root + "/") else {
                return nil
            }
        }
        return canonical
    }

    /// `file.swift:12` / `file.swift:12:4` → `file.swift` when the bare path exists
    /// (or always strip when the suffixed path does not).
    private static func stripSourceLocationSuffix(_ path: String) -> String {
        if FileManager.default.fileExists(atPath: path) {
            return path
        }
        guard let re = try? NSRegularExpression(pattern: #"^(.*):\d+(?::\d+)?$"#) else {
            return path
        }
        let ns = path as NSString
        guard let match = re.firstMatch(
            in: path,
            range: NSRange(location: 0, length: ns.length)
        ),
              match.numberOfRanges >= 2
        else {
            return path
        }
        return ns.substring(with: match.range(at: 1))
    }

    // MARK: - Launch strategies

    private static func openViaAppleTerminal(_ command: String) throws {
        do {
            try openViaCommandScript(command, application: "com.apple.Terminal")
        } catch {
            let primary = error
            // Last resort — needs Automation permission for Terminal.
            do {
                try openViaAppleScript(command)
            } catch {
                throw TerminalLauncherError.openFailed(
                    """
                    \(primary.localizedDescription)
                    AppleScript fallback also failed: \(error.localizedDescription)
                    """
                )
            }
        }
    }

    /// Write an executable `.command` script and open it with a bundle id,
    /// application path, or the user's default document handler when nil.
    private static func openViaCommandScript(
        _ command: String,
        application: String?
    ) throws {
        let scriptURL = try writeCommandScript(
            command,
            closesAppleTerminalWindow: application == "com.apple.Terminal"
        )
        var cleanupWasScheduled = false
        defer {
            // Do not leave a command (which may contain project/session details)
            // behind when both launch attempts fail.
            if !cleanupWasScheduled {
                try? FileManager.default.removeItem(at: scriptURL)
            }
        }

        // Launch through open(1), which handles GUI app activation correctly.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        if let application {
            if application.hasSuffix(".app") || application.contains("/") {
                process.arguments = ["-na", application, scriptURL.path]
            } else {
                process.arguments = ["-b", application, scriptURL.path]
            }
        } else {
            process.arguments = [scriptURL.path]
        }
        let errPipe = Pipe()
        let outPipe = Pipe()
        process.standardError = errPipe
        process.standardOutput = outPipe

        do {
            try process.run()
        } catch {
            throw TerminalLauncherError.openFailed(error.localizedDescription)
        }
        process.waitUntilExit()

        if process.terminationStatus == 0 {
            scheduleScriptCleanup(scriptURL)
            cleanupWasScheduled = true
            return
        }

        let errText = String(
            data: errPipe.fileHandleForReading.readDataToEndOfFile(),
            encoding: .utf8
        )?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        throw TerminalLauncherError.openFailed(errText.isEmpty ? "open failed" : errText)
    }

    private static func openViaKitty(_ command: String) throws {
        guard let kittyPath = resolveKittyPath() else {
            throw TerminalLauncherError.terminalUnavailable(
                "Kitty is not installed in /Applications, ~/.local, or PATH."
            )
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: kittyPath)
        process.arguments = ["/bin/zsh", "-lc", command]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw TerminalLauncherError.openFailed("Could not launch Kitty: \(error.localizedDescription)")
        }
    }

    private static func resolveKittyPath(
        workspace: NSWorkspace = .shared,
        fileManager: FileManager = .default
    ) -> String? {
        if let runningPath = workspace.runningApplications.first(where: {
            $0.bundleIdentifier == kittyBundleIdentifier && !$0.isTerminated
        })?.executableURL?.path,
           fileManager.isExecutableFile(atPath: runningPath)
        {
            return runningPath
        }

        let home = fileManager.homeDirectoryForCurrentUser.path
        let candidates = [
            "/Applications/kitty.app/Contents/MacOS/kitty",
            "\(home)/Applications/kitty.app/Contents/MacOS/kitty",
            "\(home)/.local/kitty.app/Contents/MacOS/kitty",
        ]
        if let found = candidates.first(where: { fileManager.isExecutableFile(atPath: $0) }) {
            return found
        }
        return CodexCLI.lookupOnPath(
            name: "kitty",
            path: CodexCLI.enrichedPATH(fileManager: fileManager),
            fileManager: fileManager
        )
    }

    private static func isApplication(atPath path: String) -> Bool {
        guard !path.isEmpty else { return false }
        var isDirectory: ObjCBool = false
        return path.hasSuffix(".app")
            && FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    private static func writeCommandScript(
        _ command: String,
        closesAppleTerminalWindow: Bool
    ) throws -> URL {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory
            .appendingPathComponent("AgentRunMap-terminal", isDirectory: true)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        } catch {
            throw TerminalLauncherError.writeFailed(error.localizedDescription)
        }

        let scriptURL = dir.appendingPathComponent("run-\(UUID().uuidString).command")
        // Keep the script minimal: run the command; pause only on failure so the
        // user can read the error. Interactive codex sessions stay open themselves.
        //
        // Important: in zsh, `status` is a read-only special parameter (alias of $?).
        // Never assign to it — that aborts the script after codex exits.
        let closeInvocation = closesAppleTerminalWindow ? "close_this_terminal_window" : ":"
        let body = """
        #!/bin/zsh
        # Generated by Agent Run Map — safe to delete.
        # Note: zsh's `status` is read-only (same as $?); never assign to it.
        close_this_terminal_window() {
          local this_tty="$(tty 2>/dev/null || true)"
          if [[ -n "${this_tty}" ]]; then
            # Closing while this script is still Terminal's foreground process
            # is rejected as "window is busy". Detach and delay the Apple event
            # until after this shell exits, then close only the matching tty.
            /usr/bin/osascript \
              -e 'delay 0.4' \
              -e "tell application \\"Terminal\\" to close (every window whose tty of selected tab is \\"${this_tty}\\")" \
              </dev/null >/dev/null 2>&1 &!
          fi
        }
        set +e
        \(command)
        exit_code=$?
        if (( exit_code != 0 )); then
          echo ""
          echo "Command exited with status ${exit_code}. Press Return to close."
          read -r _
          \(closeInvocation)
          exit "${exit_code}"
        fi
        \(closeInvocation)
        exit 0
        """
        do {
            try body.write(to: scriptURL, atomically: true, encoding: .utf8)
            try fm.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: scriptURL.path
            )
        } catch {
            throw TerminalLauncherError.writeFailed(error.localizedDescription)
        }
        return scriptURL
    }

    /// Last resort — needs Automation permission for Terminal.
    private static func openViaAppleScript(_ command: String) throws {
        let escaped = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")

        let source = """
        tell application "Terminal"
            activate
            do script "\(escaped)"
        end tell
        """
        var error: NSDictionary?
        guard let script = NSAppleScript(source: source) else {
            throw TerminalLauncherError.openFailed("Could not create AppleScript.")
        }
        script.executeAndReturnError(&error)
        if let error {
            let message = error[NSAppleScript.errorMessage] as? String
                ?? error.description
            throw TerminalLauncherError.openFailed(message)
        }
    }

    /// Best-effort cleanup after Terminal has had time to start the script.
    private static func scheduleScriptCleanup(_ url: URL) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 120) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - Shell builders

    /// Single-quote for POSIX shells: `'foo'\''bar'` for `foo'bar`.
    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Build `cd … && codex resume|fork <id> [prompt]`.
    static func codexSessionCommand(
        verb: String,
        sessionId: String,
        cwd: String?,
        prompt: String? = nil,
        codexPath: String = CodexCLI.resolvePath()
    ) -> String {
        var parts: [String] = []
        if let cwd, !cwd.isEmpty {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: cwd, isDirectory: &isDirectory),
               isDirectory.boolValue
            {
                parts.append("cd \(shellQuote(cwd))")
            }
        }
        var codexParts = [shellQuote(codexPath), verb, shellQuote(sessionId)]
        if let prompt, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            codexParts.append(shellQuote(prompt))
        }
        parts.append(codexParts.joined(separator: " "))
        return parts.joined(separator: " && ")
    }

    static func copyToPasteboard(_ text: String) -> Bool {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }
}
