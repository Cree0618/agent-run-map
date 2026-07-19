import Foundation

/// Shared resolution for the local Codex CLI binary.
///
/// Installs are **not** Homebrew-only. Official paths (as of 2026):
/// - Official installer: `curl … | sh` → `~/.local/bin/codex`
/// - npm (recommended in many docs): `npm i -g @openai/codex` → npm global bin
///   (nvm / fnm / volta / asdf / pnpm / yarn prefixes vary)
/// - Homebrew cask: `brew install --cask codex` → `/opt/homebrew/bin` or `/usr/local/bin`
/// - Manual / GitHub release binary (user-chosen path)
///
/// Resolution order:
/// 1. UserDefaults `CodexCLIPath`
/// 2. Environment `CODEX_CLI`
/// 3. Known install locations (absolute paths)
/// 4. `command -v codex` on an expanded PATH and via a login shell
/// 5. Bare `"codex"` (works when Terminal runs a login shell with PATH set up)
enum CodexCLI {
    static let pathDefaultsKey = "CodexCLIPath"
    static let pathEnvironmentKey = "CODEX_CLI"

    /// Prefer UserDefaults override, then env, then discovery, else `"codex"`.
    static func resolvePath(
        fileManager: FileManager = .default,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        userDefaults: UserDefaults = .standard
    ) -> String {
        resolveExecutablePath(
            fileManager: fileManager,
            environment: environment,
            userDefaults: userDefaults
        ) ?? "codex"
    }

    /// Resolve a concrete executable path, or return nil when Codex is unavailable.
    static func resolveExecutablePath(
        fileManager: FileManager = .default,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        userDefaults: UserDefaults = .standard
    ) -> String? {
        if let override = userDefaults.string(forKey: pathDefaultsKey)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty,
           fileManager.isExecutableFile(atPath: override)
        {
            return override
        }
        if let env = environment[pathEnvironmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty,
           fileManager.isExecutableFile(atPath: env)
        {
            return env
        }

        for path in candidateAbsolutePaths(fileManager: fileManager, environment: environment) {
            if fileManager.isExecutableFile(atPath: path) {
                return path
            }
        }

        if let fromWhich = lookupOnPath(
            name: "codex",
            path: enrichedPATH(environment: environment, fileManager: fileManager),
            fileManager: fileManager
        ) {
            return fromWhich
        }

        if let fromLogin = lookupViaLoginShell(name: "codex", fileManager: fileManager) {
            return fromLogin
        }

        return nil
    }

    /// True when we found a concrete executable on disk (not only bare `"codex"`).
    static func isResolvedExecutable(
        fileManager: FileManager = .default,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        userDefaults: UserDefaults = .standard
    ) -> Bool {
        resolveExecutablePath(
            fileManager: fileManager,
            environment: environment,
            userDefaults: userDefaults
        ) != nil
    }

    /// PATH suitable for spawning Codex / node tooling when the app was launched
    /// from Finder (minimal GUI PATH).
    static func enrichedPATH(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> String {
        let home = fileManager.homeDirectoryForCurrentUser.path
        var dirs: [String] = []

        // User-controlled install dirs first (official installer, npm-global, shims).
        dirs += [
            "\(home)/.local/bin",
            "\(home)/.npm-global/bin",
            "\(home)/.volta/bin",
            "\(home)/.asdf/shims",
            "\(home)/.cargo/bin",
            "\(home)/.bun/bin",
            "\(home)/.yarn/bin",
            "\(home)/.pnpm",
            "\(home)/Library/pnpm",
            "\(home)/.local/share/pnpm",
            "\(home)/.config/yarn/global/node_modules/.bin",
        ]

        // Version managers: latest node bin dirs (shallow scan).
        dirs += versionManagerBinDirs(home: home, fileManager: fileManager)

        // Package managers / system.
        dirs += [
            "/opt/homebrew/bin",
            "/opt/homebrew/sbin",
            "/usr/local/bin",
            "/usr/local/sbin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin",
        ]

        let existing = environment["PATH"] ?? ""
        let existingParts = existing.split(separator: ":").map(String.init)
        var seen = Set<String>()
        var ordered: [String] = []
        for d in dirs + existingParts {
            guard !d.isEmpty, seen.insert(d).inserted else { continue }
            ordered.append(d)
        }
        return ordered.joined(separator: ":")
    }

    /// Short install hint for error UIs.
    static var installHint: String {
        """
        Install Codex CLI (any one):
          curl -fsSL https://chatgpt.com/codex/install.sh | sh
          npm install -g @openai/codex
          brew install --cask codex
        Then ensure `codex` is on your PATH, or set:
          defaults write local.AgentRunMap CodexCLIPath "/full/path/to/codex"
        """
    }

    // MARK: - Candidates

    /// Absolute paths to try before PATH lookup.
    static func candidateAbsolutePaths(
        fileManager: FileManager = .default,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        let home = fileManager.homeDirectoryForCurrentUser.path
        var paths: [String] = []

        // Official standalone installer (`install.sh` → ~/.local/bin/codex → packages/standalone/current).
        paths.append("\(home)/.local/bin/codex")
        let standaloneCurrent = "\(home)/.codex/packages/standalone/current"
        paths.append("\(standaloneCurrent)/codex")
        paths.append("\(standaloneCurrent)/bin/codex")

        // Homebrew cask / formula (Apple Silicon + Intel).
        paths += [
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex",
        ]

        // Common npm / node global prefixes (without scanning every nvm version yet).
        paths += [
            "\(home)/.npm-global/bin/codex",
            "\(home)/.volta/bin/codex",
            "\(home)/.asdf/shims/codex",
            "\(home)/.cargo/bin/codex",
            "\(home)/.bun/bin/codex",
            "\(home)/.yarn/bin/codex",
            "\(home)/Library/pnpm/codex",
            "\(home)/.local/share/pnpm/codex",
        ]

        // nvm / fnm / asdf-installed node bins (newest first).
        for binDir in versionManagerBinDirs(home: home, fileManager: fileManager) {
            paths.append("\(binDir)/codex")
        }

        // npm prefix from environment if set.
        if let prefix = environment["npm_config_prefix"] ?? environment["NPM_CONFIG_PREFIX"],
           !prefix.isEmpty
        {
            paths.append("\(prefix)/bin/codex")
        }
        if let prefix = environment["PREFIX"], !prefix.isEmpty {
            paths.append("\(prefix)/bin/codex")
        }

        // Deduplicate while preserving order.
        var seen = Set<String>()
        return paths.filter { seen.insert($0).inserted }
    }

    private static func versionManagerBinDirs(
        home: String,
        fileManager: FileManager
    ) -> [String] {
        var dirs: [String] = []

        // nvm: ~/.nvm/versions/node/vX.Y.Z/bin
        let nvmRoot = "\(home)/.nvm/versions/node"
        if let versions = try? fileManager.contentsOfDirectory(atPath: nvmRoot) {
            let sorted = versions.sorted(by: versionSortDescending)
            for v in sorted.prefix(8) {
                dirs.append("\(nvmRoot)/\(v)/bin")
            }
        }

        // fnm: ~/.local/share/fnm/node-versions/.../installation/bin  or aliases/default
        let fnmRoots = [
            "\(home)/.local/share/fnm",
            "\(home)/.fnm",
        ]
        for root in fnmRoots {
            let aliasDefault = "\(root)/aliases/default/bin"
            if fileManager.fileExists(atPath: aliasDefault) {
                dirs.append(aliasDefault)
            }
            let nodeVersions = "\(root)/node-versions"
            if let versions = try? fileManager.contentsOfDirectory(atPath: nodeVersions) {
                for v in versions.sorted(by: versionSortDescending).prefix(6) {
                    let bin = "\(nodeVersions)/\(v)/installation/bin"
                    if fileManager.fileExists(atPath: bin) {
                        dirs.append(bin)
                    }
                }
            }
        }

        // asdf: ~/.asdf/installs/nodejs/X.Y.Z/bin
        let asdfNode = "\(home)/.asdf/installs/nodejs"
        if let versions = try? fileManager.contentsOfDirectory(atPath: asdfNode) {
            for v in versions.sorted(by: versionSortDescending).prefix(6) {
                dirs.append("\(asdfNode)/\(v)/bin")
            }
        }

        return dirs
    }

    /// Prefer higher version strings first (best-effort, not semver-perfect).
    private static func versionSortDescending(_ a: String, _ b: String) -> Bool {
        a.compare(b, options: [.numeric, .caseInsensitive]) == .orderedDescending
    }

    // MARK: - PATH / shell lookup

    /// Walk PATH entries for an executable named `name`.
    static func lookupOnPath(
        name: String,
        path: String,
        fileManager: FileManager = .default
    ) -> String? {
        for dir in path.split(separator: ":").map(String.init) {
            let candidate = (dir as NSString).appendingPathComponent(name)
            if fileManager.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    /// Ask the user's login shell where `codex` is (covers nvm/fnm hooks in .zprofile).
    static func lookupViaLoginShell(
        name: String,
        fileManager: FileManager = .default
    ) -> String? {
        // Prefer the user's $SHELL if it exists.
        var candidates: [String] = []
        if let shell = ProcessInfo.processInfo.environment["SHELL"],
           fileManager.isExecutableFile(atPath: shell)
        {
            candidates.append(shell)
        }
        candidates += ["/bin/zsh", "/bin/bash"]

        var seen = Set<String>()
        for shell in candidates where seen.insert(shell).inserted {
            if let path = runCommandV(shell: shell, name: name),
               fileManager.isExecutableFile(atPath: path)
            {
                return path
            }
        }
        return nil
    }

    private static func runCommandV(shell: String, name: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        // Login + interactive-off: loads profile so nvm/fnm PATH hooks run.
        // `-c` runs a one-shot command.
        process.arguments = ["-l", "-c", "command -v \(name) 2>/dev/null"]
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return nil
        }

        // Bound wait: login shells can be slow; don't hang the UI thread forever.
        // Callers should invoke off the main actor when possible.
        let deadline = Date().addingTimeInterval(2.5)
        while process.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if process.isRunning {
            process.terminate()
            return nil
        }

        let data = out.fileHandleForReading.readDataToEndOfFile()
        guard let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !text.isEmpty,
            !text.contains("\n"),
            text.hasPrefix("/")
        else {
            return nil
        }
        return text
    }
}
