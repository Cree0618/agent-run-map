import Foundation

enum CodexAppServerError: LocalizedError {
    case codexNotFound
    case processFailed(String)
    case protocolError(String)
    case noThreadId

    var errorDescription: String? {
        switch self {
        case .codexNotFound:
            return "Codex CLI not found. \(CodexCLI.installHint)"
        case .processFailed(let detail):
            return "Codex app-server failed: \(detail)"
        case .protocolError(let detail):
            return "Codex app-server protocol error: \(detail)"
        case .noThreadId:
            return "Codex app-server forked a thread but returned no id."
        }
    }
}

/// One-shot JSON-RPC client for experimental `codex app-server` (stdio).
///
/// Used for mid-run `thread/fork` with `lastTurnId`. Soft-fail is the caller's job.
actor CodexAppServerClient {
    struct ForkResult: Sendable {
        let newThreadId: String
    }

    private let codexPath: String?

    init(codexPath: String? = CodexCLI.resolveExecutablePath()) {
        self.codexPath = codexPath
    }

    /// Fork `threadId` through `lastTurnId` (inclusive). Returns the new thread's id.
    func forkThroughTurn(
        threadId: String,
        lastTurnId: String,
        cwd: String? = nil
    ) async throws -> ForkResult {
        guard !threadId.isEmpty, !lastTurnId.isEmpty else {
            throw CodexAppServerError.protocolError("threadId and lastTurnId are required.")
        }
        guard let codexPath else {
            throw CodexAppServerError.codexNotFound
        }

        let process = Process()
        if codexPath.contains("/") {
            process.executableURL = URL(fileURLWithPath: codexPath)
            process.arguments = ["app-server", "--listen", "stdio://"]
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["codex", "app-server", "--listen", "stdio://"]
        }
        process.standardInput = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        let stderrCapture = BoundedPipeCapture(pipe: stderr)
        process.standardOutput = stdout
        process.standardError = stderr

        var env = ProcessInfo.processInfo.environment
        // Finder launches have a minimal PATH; cover npm/nvm/install.sh/Homebrew.
        env["PATH"] = CodexCLI.enrichedPATH(environment: env)
        process.environment = env

        do {
            try process.run()
        } catch {
            throw CodexAppServerError.processFailed(error.localizedDescription)
        }

        guard let stdin = process.standardInput as? Pipe else {
            process.terminate()
            throw CodexAppServerError.processFailed("No stdin pipe.")
        }

        defer {
            if process.isRunning {
                process.terminate()
            }
        }

        // Read loop on a background queue while we write requests.
        let reader = JSONRPCLineReader(pipe: stdout)

        // 1) initialize
        let initParams: [String: Any] = [
            "clientInfo": [
                "name": "AgentRunMap",
                "title": "Agent Run Map",
                "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0",
            ],
            "capabilities": [
                "experimentalApi": true,
            ],
        ]
        _ = try await sendRequest(
            id: 1,
            method: "initialize",
            params: initParams,
            stdin: stdin.fileHandleForWriting,
            reader: reader
        )

        // App-server requires the initialized notification after the handshake.
        try? writeMessage(
            [
                "method": "initialized",
                "params": [:] as [String: Any],
            ],
            to: stdin.fileHandleForWriting
        )

        // 2) thread/fork
        var forkParams: [String: Any] = [
            "threadId": threadId,
            "lastTurnId": lastTurnId,
        ]
        if let cwd, !cwd.isEmpty {
            forkParams["cwd"] = cwd
        }

        let result = try await sendRequest(
            id: 2,
            method: "thread/fork",
            params: forkParams,
            stdin: stdin.fileHandleForWriting,
            reader: reader
        )

        try? stdin.fileHandleForWriting.close()

        let newId = extractThreadId(from: result)
        guard let newId, !newId.isEmpty else {
            throw CodexAppServerError.noThreadId
        }
        _ = stderrCapture
        return ForkResult(newThreadId: newId)
    }

    // MARK: - JSON-RPC helpers

    private func sendRequest(
        id: Int,
        method: String,
        params: [String: Any],
        stdin: FileHandle,
        reader: JSONRPCLineReader
    ) async throws -> [String: Any] {
        try writeMessage(
            [
                "id": id,
                "method": method,
                "params": params,
            ],
            to: stdin
        )

        let deadline = Date().addingTimeInterval(25)
        while Date() < deadline {
            try Task.checkCancellation()
            guard let rpcMessage = try await reader.readMessage(timeout: 2) else {
                continue
            }
            let message = rpcMessage.value
            // Skip notifications (no id).
            if message["id"] == nil { continue }
            // Ignore unrelated responses or server-initiated requests. Only the
            // response with our exact request id can satisfy this call.
            guard Self.requestID(message["id"]) == id else { continue }
            if let err = message["error"] as? [String: Any] {
                let msg = err["message"] as? String ?? String(describing: err)
                throw CodexAppServerError.protocolError("\(method): \(msg)")
            }
            if let result = message["result"] as? [String: Any] {
                return result
            }
            // Some servers return result as nested under different shapes.
            if message["result"] != nil {
                return message
            }
        }
        throw CodexAppServerError.protocolError("Timed out waiting for \(method) response.")
    }

    private static func requestID(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? String { return Int(value) }
        return nil
    }

    private func writeMessage(_ object: [String: Any], to handle: FileHandle) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [])
        var line = data
        line.append(contentsOf: [0x0A]) // newline-delimited JSON
        try handle.write(contentsOf: line)
    }

    private func extractThreadId(from result: [String: Any]) -> String? {
        if let thread = result["thread"] as? [String: Any] {
            if let id = thread["id"] as? String { return id }
            if let id = thread["threadId"] as? String { return id }
            if let id = thread["thread_id"] as? String { return id }
        }
        if let id = result["threadId"] as? String { return id }
        if let id = result["id"] as? String { return id }
        // Deep search once level
        for value in result.values {
            if let dict = value as? [String: Any], let id = dict["id"] as? String, id.count >= 8 {
                return id
            }
        }
        return nil
    }
}

// MARK: - Line reader

/// Reads the documented newline-delimited JSON protocol without blocking the
/// caller. FileHandle.availableData is only touched from readabilityHandler,
/// where the system has already signaled that bytes (or EOF) are available.
private final class JSONRPCLineReader: @unchecked Sendable {
    private let handle: FileHandle
    private var buffer = Data()
    private var queued: [Result<JSONRPCMessage?, Error>] = []
    private var waiter: (id: UUID, resume: (Result<JSONRPCMessage?, Error>) -> Void)?
    private var reachedEOF = false
    private let lock = NSLock()
    private let maxMessageBytes = 64 * 1024 * 1024
    private let maxQueuedMessages = 1_024

    init(pipe: Pipe) {
        self.handle = pipe.fileHandleForReading
        handle.readabilityHandler = { [weak self] readable in
            self?.ingest(readable.availableData)
        }
    }

    deinit {
        handle.readabilityHandler = nil
    }

    func readMessage(timeout: TimeInterval) async throws -> JSONRPCMessage? {
        let token = UUID()
        return try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if !queued.isEmpty {
                let result = queued.removeFirst()
                lock.unlock()
                continuation.resume(with: result)
                return
            }
            if reachedEOF {
                lock.unlock()
                continuation.resume(
                    throwing: CodexAppServerError.processFailed("app-server closed stdout.")
                )
                return
            }
            waiter = (token, { result in continuation.resume(with: result) })
            lock.unlock()

            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.timeOutWaiter(token)
            }
        }
    }

    private func ingest(_ data: Data) {
        var delivery: ((Result<JSONRPCMessage?, Error>) -> Void)?
        var resultToDeliver: Result<JSONRPCMessage?, Error>?
        lock.lock()
        if data.isEmpty {
            reachedEOF = true
            if !buffer.isEmpty {
                queued.append(.failure(CodexAppServerError.protocolError("Truncated JSON response.")))
                buffer.removeAll(keepingCapacity: false)
            }
        } else {
            buffer.append(data)
            parseAvailableLinesLocked()
        }
        if let active = waiter, !queued.isEmpty {
            waiter = nil
            delivery = active.resume
            resultToDeliver = queued.removeFirst()
        } else if let active = waiter, reachedEOF {
            waiter = nil
            delivery = active.resume
            resultToDeliver = .failure(
                CodexAppServerError.processFailed("app-server closed stdout.")
            )
        }
        lock.unlock()
        if let delivery, let resultToDeliver { delivery(resultToDeliver) }
    }

    private func parseAvailableLinesLocked() {
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer.subdata(in: buffer.startIndex ..< newline)
            buffer.removeSubrange(buffer.startIndex ... newline)
            let trimmed = line.trimmingPrefix(while: { $0 == 0x0D || $0 == 0x20 || $0 == 0x09 })
            if trimmed.isEmpty { continue }
            guard trimmed.count <= maxMessageBytes else {
                queued.append(.failure(CodexAppServerError.protocolError("JSON response exceeded 64 MB.")))
                continue
            }
            do {
                let object = try JSONSerialization.jsonObject(with: Data(trimmed))
                guard let message = object as? [String: Any] else {
                    throw CodexAppServerError.protocolError("Received a non-object JSON message.")
                }
                queued.append(.success(JSONRPCMessage(value: message)))
            } catch {
                queued.append(.failure(error))
            }
            if queued.count > maxQueuedMessages {
                queued = [.failure(CodexAppServerError.protocolError("Too many queued app-server messages."))]
                buffer.removeAll(keepingCapacity: false)
                break
            }
        }
        if buffer.count > maxMessageBytes {
            queued.append(.failure(CodexAppServerError.protocolError("JSON response exceeded 64 MB.")))
            buffer.removeAll(keepingCapacity: false)
        }
    }

    private func timeOutWaiter(_ id: UUID) {
        var resume: ((Result<JSONRPCMessage?, Error>) -> Void)?
        lock.lock()
        if waiter?.id == id {
            resume = waiter?.resume
            waiter = nil
        }
        lock.unlock()
        resume?(.success(nil))
    }
}

/// JSONSerialization's `[String: Any]` is not statically Sendable. The reader
/// creates each value once and the client only reads it after delivery.
private struct JSONRPCMessage: @unchecked Sendable {
    let value: [String: Any]
}

/// Continuously drains stderr so a verbose subprocess cannot fill its pipe and
/// deadlock. Retain only a small suffix for future diagnostics.
private final class BoundedPipeCapture: @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSLock()
    private var data = Data()
    private let limit = 32 * 1024

    init(pipe: Pipe) {
        handle = pipe.fileHandleForReading
        handle.readabilityHandler = { [weak self] readable in
            self?.append(readable.availableData)
        }
    }

    deinit { handle.readabilityHandler = nil }

    private func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        lock.lock()
        data.append(chunk)
        if data.count > limit {
            data.removeFirst(data.count - limit)
        }
        lock.unlock()
    }
}

private extension Data {
    func trimmingPrefix(while predicate: (UInt8) -> Bool) -> Data {
        var start = startIndex
        while start < endIndex, predicate(self[start]) {
            start = index(after: start)
        }
        return subdata(in: start ..< endIndex)
    }
}
