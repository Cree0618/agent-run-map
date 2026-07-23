import Darwin
import Foundation

enum GraphScriptError: LocalizedError {
    case scriptNotFound
    case launchFailed(String)
    case pythonFailed(Int32, String)
    case decodeFailed(String)
    case timedOut
    case outputTooLarge

    var errorDescription: String? {
        switch self {
        case .scriptNotFound:
            return "Could not find scripts/codex_run_graph.py. Set the script path in the app or run from the repo."
        case .launchFailed(let detail):
            return "Could not start Python: \(detail)"
        case .pythonFailed(let code, let stderr):
            return "Graph script failed (exit \(code)): \(stderr)"
        case .decodeFailed(let detail):
            return "Could not parse graph JSON: \(detail)"
        case .timedOut:
            return "Graph parsing exceeded the 60-second safety limit."
        case .outputTooLarge:
            return "Graph output exceeded the 64 MB safety limit."
        }
    }
}

/// Runs the repo's Python prototype and decodes JSON.
/// Keeps graph logic out of Swift while we iterate.
actor GraphScriptRunner {
    private let fileManager = FileManager.default

    /// Resolve `codex_run_graph.py` for development and bundled use.
    nonisolated func resolveScriptPath() -> URL? {
        let fileManager = FileManager.default
        var candidates: [URL] = []

        // 1) Explicit override (UserDefaults / env)
        if let override = UserDefaults.standard.string(forKey: "GraphScriptPath"), !override.isEmpty {
            candidates.append(URL(fileURLWithPath: override))
        }
        if let env = ProcessInfo.processInfo.environment["AGENT_RUN_MAP_SCRIPT"], !env.isEmpty {
            candidates.append(URL(fileURLWithPath: env))
        }

        // 2) Bundled resource (optional future)
        if let bundled = Bundle.main.url(forResource: "codex_run_graph", withExtension: "py") {
            candidates.append(bundled)
        }

        #if DEBUG
        // 3) Development-only source-tree lookup. Release builds must use the
        // bundled parser (or an explicit user override).
        let thisFile = URL(fileURLWithPath: #filePath)
        var dir = thisFile.deletingLastPathComponent()
        for _ in 0..<8 {
            let hit = dir
                .appendingPathComponent("scripts")
                .appendingPathComponent("codex_run_graph.py")
            candidates.append(hit)
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { break }
            dir = parent
        }
        #endif

        for url in candidates {
            if fileManager.fileExists(atPath: url.path) {
                return url
            }
        }
        return nil
    }

    func listSessions(limit: Int? = nil) async throws -> [SessionSummary] {
        var arguments = ["--list", "--json"]
        if let limit {
            arguments += ["--list-limit", String(limit)]
        }
        let data = try await run(arguments: arguments)
        do {
            let decoded = try JSONDecoder().decode(SessionListResponse.self, from: data)
            return decoded.sessions
        } catch {
            throw decodeError(error, data: data)
        }
    }

    func loadGraph(rolloutPath: String, full: Bool = false) async throws -> RunGraphPayload {
        var args = [rolloutPath, "--json"]
        if full {
            args.append("--full")
        }
        let data = try await run(arguments: args)
        do {
            return try JSONDecoder().decode(RunGraphPayload.self, from: data)
        } catch {
            throw decodeError(error, data: data)
        }
    }

    private func decodeError(_ error: Error, data: Data) -> GraphScriptError {
        // Include a bounded snippet so schema drift is diagnosable in the UI.
        let snippet = String(data: data.prefix(600), encoding: .utf8) ?? "(non-UTF-8 output)"
        return .decodeFailed("\(error)\n\nJSON head:\n\(snippet)")
    }

    private func run(arguments: [String]) async throws -> Data {
        guard let script = resolveScriptPath() else {
            throw GraphScriptError.scriptNotFound
        }

        let process = Process()
        let stdout = Pipe()
        let stderr = Pipe()

        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", script.path] + arguments
        process.standardOutput = stdout
        process.standardError = stderr

        // Prefer login-shell PATH so pyenv/homebrew python works when launched from Finder.
        var env = ProcessInfo.processInfo.environment
        if let path = env["PATH"], !path.contains(".pyenv") {
            env["PATH"] =
                "\(fileManager.homeDirectoryForCurrentUser.path)/.pyenv/shims:/opt/homebrew/bin:/usr/local/bin:\(path)"
        }
        process.environment = env

        do {
            try process.run()
        } catch {
            try? stdout.fileHandleForReading.close()
            try? stdout.fileHandleForWriting.close()
            try? stderr.fileHandleForReading.close()
            try? stderr.fileHandleForWriting.close()
            throw GraphScriptError.launchFailed(error.localizedDescription)
        }

        // Process copied these pipe ends into the child. Close the parent's
        // copies so readers see EOF and each poll frees all four handles.
        try? stdout.fileHandleForWriting.close()
        try? stderr.fileHandleForWriting.close()

        // Drain both pipes while Python is running. Waiting for termination before
        // reading can deadlock once a large graph fills the OS pipe buffer.
        let stdoutTask = Task.detached(priority: .userInitiated) {
            Self.readBounded(stdout.fileHandleForReading, limit: 64 * 1024 * 1024)
        }
        let stderrTask = Task.detached(priority: .userInitiated) {
            Self.readBounded(stderr.fileHandleForReading, limit: 256 * 1024)
        }

        let deadline = Date().addingTimeInterval(60)
        var timedOut = false
        while process.isRunning {
            if Task.isCancelled || Date() >= deadline {
                timedOut = Date() >= deadline
                process.terminate()
                try? await Task.sleep(nanoseconds: 250_000_000)
                if process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
                break
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        // The loop already observed process.isRunning become false. Calling
        // waitUntilExit() after that can miss Foundation's exit notification
        // and wait forever, which blocks every later request on this actor.

        let outCapture = await stdoutTask.value
        let errCapture = await stderrTask.value
        try? stdout.fileHandleForReading.close()
        try? stderr.fileHandleForReading.close()
        if Task.isCancelled { throw CancellationError() }
        if timedOut { throw GraphScriptError.timedOut }
        if outCapture.overflowed { throw GraphScriptError.outputTooLarge }

        let status = process.terminationStatus
        let errText = String(data: errCapture.data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if status != 0 {
            throw GraphScriptError.pythonFailed(
                status,
                errText.isEmpty ? "(no stderr)" : String(errText.prefix(8_000))
            )
        }
        return outCapture.data
    }

    private nonisolated static func readBounded(
        _ handle: FileHandle,
        limit: Int
    ) -> (data: Data, overflowed: Bool) {
        var result = Data()
        var overflowed = false
        while let chunk = try? handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            let remaining = max(0, limit - result.count)
            if chunk.count > remaining { overflowed = true }
            if remaining > 0 { result.append(chunk.prefix(remaining)) }
        }
        return (result, overflowed)
    }
}
