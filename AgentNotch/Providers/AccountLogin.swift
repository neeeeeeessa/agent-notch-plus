import AppKit
import Darwin
import Foundation

nonisolated struct AccountPaths: Sendable {
    var baseDirectory = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        .appendingPathComponent(".config/agent-notch-plus/accounts", isDirectory: true)

    func location(for slot: AccountSlotID) throws -> URL {
        guard let instanceID = slot.instanceID, AccountSlotID.isValidInstanceID(instanceID) else {
            throw UsageProviderError.unavailable("An isolated account is required.")
        }
        return baseDirectory.standardizedFileURL
            .appendingPathComponent(slot.vendor.rawValue, isDirectory: true)
            .appendingPathComponent(instanceID, isDirectory: true)
    }

    func directory(for slot: AccountSlotID, create: Bool = true) throws -> URL {
        let directory = try location(for: slot)
        if create {
            try FileManager.default.createDirectory(
                at: baseDirectory.standardizedFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        for component in [baseDirectory.standardizedFileURL, directory.deletingLastPathComponent(), directory] {
            try Self.privateDirectory(component, create: create)
        }
        return directory
    }

    func removeDirectory(for slot: AccountSlotID) {
        guard let directory = try? directory(for: slot, create: false) else { return }
        try? FileManager.default.removeItem(at: directory)
    }

    static func privateDirectory(_ url: URL, create: Bool) throws {
        if create, mkdir(url.path, 0o700) != 0, errno != EEXIST {
            throw UsageProviderError.unavailable("The private account directory could not be created.")
        }
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else {
            throw UsageProviderError.unavailable("The private account directory is missing or unsafe.")
        }
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw UsageProviderError.unavailable("The private account directory could not be opened.")
        }
        defer { close(fd) }
        guard fstat(fd, &info) == 0, info.st_uid == getuid(),
            info.st_mode & 0o777 == 0o700 || (create && fchmod(fd, 0o700) == 0)
        else { throw UsageProviderError.unavailable("The account directory must be private.") }
    }

    static func readOwnedFile(_ url: URL, limit: Int = 256 * 1024) -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG,
            info.st_size <= limit, let data = try? handle.read(upToCount: limit + 1), data.count <= limit
        else { return nil }
        return data
    }
}

nonisolated protocol AccountLoginPerforming: Sendable {
    func signIn(slot: AccountSlotID) async throws
    func remove(slot: AccountSlotID) async
}

nonisolated struct VendorAccountLoginRunner: AccountLoginPerforming {
    var paths = AccountPaths()

    static var home: String { NSHomeDirectory() }
    static var claudeCandidates: [String] {
        [home + "/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude", home + "/.claude/local/claude"]
    }
    static var codexCandidates: [String] {
        ["/opt/homebrew/bin/codex", "/usr/local/bin/codex", home + "/.local/bin/codex",
         "/Applications/Codex.app/Contents/Resources/codex"]
    }

    static func executable(in candidates: [String]) -> URL? {
        candidates.lazy.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() }.first { url in
            (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                && FileManager.default.isExecutableFile(atPath: url.path)
        }
    }

    static var basicEnvironment: [String: String] {
        var env = ProcessInfo.processInfo.environment.filter { ["HOME", "PATH", "USER", "LANG", "TMPDIR"].contains($0.key) }
        if env["PATH"]?.isEmpty != false {
            env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        }
        return env
    }

    static func claudeEnvironment(_ directory: URL) -> [String: String] {
        let path = ClaudeOAuthStore.normalizedConfigPath(directory)
        var env = basicEnvironment
        env["CLAUDE_CONFIG_DIR"] = path
        env["CLAUDE_SECURESTORAGE_CONFIG_DIR"] = path
        return env
    }

    static func antigravityEnvironment(_ directory: URL) -> [String: String] {
        var env = basicEnvironment
        env["HOME"] = directory.path
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        env["AGY_ACP_FORCE_FILE_STORAGE"] = "1"
        env["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] = "1"
        env["AGY_CLI_DISABLE_AUTO_UPDATE"] = "1"
        return env
    }

    static func antigravityArguments(_ config: URL) -> [String] {
        ["acp", "--gemini-dir", config.path, "--app-data-dir", "antigravity-acp",
         "--disable-telemetry", "--cli_log_file", "/dev/null"]
    }

    static func antigravityExecutable() throws -> URL {
        guard let executable = AntigravityDiscovery.discoverSignedExecutables().lazy
            .map({ $0.resolvingSymlinksInPath() }).first(where: {
                AntigravityDiscovery.verifyGoogleSignedBinary(at: $0)
            }) else {
            throw UsageProviderError.unavailable("Install the Antigravity CLI (agy) or T3 Code to add another Antigravity account.")
        }
        return executable
    }

    @concurrent
    func signIn(slot: AccountSlotID) async throws {
        #if AGENTNOTCH_DEMO
        throw UsageProviderError.unavailable("Demo mode does not access accounts")
        #else
        let directory = try paths.directory(for: slot)
        var env = Self.basicEnvironment
        switch slot.vendor {
        case .claude:
            guard let exe = Self.executable(in: Self.claudeCandidates) else {
                throw UsageProviderError.unavailable("Install Claude Code to add another Claude account.")
            }
            let service = ClaudeOAuthStore.keychainService(forConfigDirectory: directory)
            guard Keychain.registerIsolatedClaudeService(service, for: slot) else {
                throw UsageProviderError.unavailable("Claude’s isolated Keychain item could not be registered.")
            }
            Keychain.clearApprovedSession(slot: slot)
            try await AccountCLI.run(exe, ["auth", "login", "--claudeai"], in: directory, env: Self.claudeEnvironment(directory))
            try Task.checkCancellation()
            await MainActor.run {
                if ProcessInfo.processInfo.environment["AGENTNOTCH_HEADLESS_TEST_HOST"] != "1"
                    && ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
                {
                    NSApp.activate()
                }
            }
            try Keychain.requestReadAccess(service: service)
        case .codex:
            guard let exe = Self.executable(in: Self.codexCandidates) else {
                throw UsageProviderError.unavailable("Install Codex CLI to add another ChatGPT account.")
            }
            try Self.configureCodex(directory)
            env["CODEX_HOME"] = directory.path
            try await AccountCLI.run(exe, ["login"], in: directory, env: env)
            let provider = CodexLocalProvider()
            guard provider.quotaAccessToken(in: AccountPaths.readOwnedFile(directory.appendingPathComponent("auth.json"))) != nil else {
                throw UsageProviderError.needsAuth("ChatGPT sign-in did not save an account.")
            }
        case .grokBuild:
            guard let exe = Self.executable(in: GrokCLIRenewal.candidatePaths) else {
                throw UsageProviderError.unavailable("Install the Grok CLI to add another Grok account.")
            }
            env["GROK_HOME"] = directory.path
            let authFile = directory.appendingPathComponent("auth.json")
            try await AccountCLI.run(exe, ["login", "--oauth"], in: directory, env: env)
            if !GrokBuildAuth.hasUsableSignIn(at: authFile) {
                try? await AccountCLI.run(exe, ["models"], in: directory, env: env, timeout: .seconds(30))
            }
            guard GrokBuildAuth.hasUsableSignIn(at: authFile) else {
                throw UsageProviderError.needsAuth(GrokBuildAuth.needsSignIn)
            }
        case .antigravity:
            let exe = try Self.antigravityExecutable()
            let config = directory.appendingPathComponent("config", isDirectory: true)
            try AccountPaths.privateDirectory(config, create: true)
            defer { AntigravityProvider.pruneEphemeralArtifacts(in: directory) }
            try await AccountCLI.withProcess(exe, Self.antigravityArguments(config), in: directory,
                env: Self.antigravityEnvironment(directory), timeout: .seconds(300), interactive: true
            ) { process in
                try await process.initialize()
                let response = try await process.request(id: 2, method: "authenticate", params: ["methodId": "oauth-personal"])
                guard response["error"] == nil, response["result"] != nil else {
                    throw UsageProviderError.needsAuth("Antigravity sign-in was cancelled or failed.")
                }
            }
        }
        try Task.checkCancellation()
        #endif
    }

    static func configureCodex(_ directory: URL) throws {
        let url = directory.appendingPathComponent("config.toml")
        let setting = "cli_auth_credentials_store = \"file\""
        let config: String
        var info = stat()
        if lstat(url.path, &info) == 0 {
            guard let data = AccountPaths.readOwnedFile(url), let text = String(data: data, encoding: .utf8) else {
                throw UsageProviderError.unavailable("The isolated Codex configuration is unsafe.")
            }
            var lines = text.components(separatedBy: "\n")
            let table = lines.firstIndex { $0.trimmingCharacters(in: .whitespaces).hasPrefix("[") } ?? lines.endIndex
            let matches = lines[..<table].indices.filter { index in
                let key = lines[index].split(separator: "=", maxSplits: 1).first?
                    .trimmingCharacters(in: .whitespaces)
                return key == "cli_auth_credentials_store" || key == "\"cli_auth_credentials_store\""
                    || key == "'cli_auth_credentials_store'"
            }
            if matches.count == 1, lines[matches[0]] == setting, info.st_mode & 0o777 == 0o600 { return }
            for index in matches.reversed() { lines.remove(at: index) }
            config = setting + "\n" + lines.joined(separator: "\n")
        } else if errno == ENOENT {
            config = setting + "\n"
        } else {
            throw UsageProviderError.unavailable("The isolated Codex configuration could not be opened.")
        }

        let temp = directory.appendingPathComponent(".config-\(UUID().uuidString.lowercased()).toml")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw UsageProviderError.unavailable("The isolated Codex configuration could not be saved.")
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer {
            try? handle.close()
            unlink(temp.path)
        }
        try handle.write(contentsOf: Data(config.utf8))
        guard rename(temp.path, url.path) == 0 else {
            throw UsageProviderError.unavailable("The isolated Codex configuration could not be saved.")
        }
    }

    @concurrent
    func remove(slot: AccountSlotID) async {
        #if !AGENTNOTCH_DEMO
        guard !slot.isPrimary else { return }
        if slot.vendor == .claude {
            if let directory = try? paths.directory(for: slot, create: false),
                let location = try? paths.location(for: slot),
                Keychain.slot(for: ClaudeOAuthStore.keychainService(forConfigDirectory: location)) == slot,
                let exe = Self.executable(in: Self.claudeCandidates) {
                try? await AccountCLI.run(exe, ["auth", "logout"], in: directory, env: Self.claudeEnvironment(directory), timeout: .seconds(5))
            }
            Keychain.unregisterIsolatedClaudeService(for: slot)
        }
        paths.removeDirectory(for: slot)
        #endif
    }
}

/// A short-lived CLI process. Only ACP speaks over pipes, and its output is never logged.
nonisolated final class AccountCLI: @unchecked Sendable {
    struct CaptureResult: Sendable {
        let status: Int32
        let stdout: Data
        let stderr: Data
    }

    private let process = Process()
    private let input: FileHandle?
    private let output: FileHandle?
    private let errorOutput: FileHandle?
    private let deadline: ContinuousClock.Instant
    private var pending = Data()

    private init(
        _ executable: URL, _ arguments: [String], directory: URL, env: [String: String],
        timeout: Duration, interactive: Bool, captureOutput: Bool = false
    ) throws {
        deadline = .now + timeout
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = env
        if captureOutput {
            let outgoing = Pipe()
            let errPipe = Pipe()
            input = nil
            output = outgoing.fileHandleForReading
            errorOutput = errPipe.fileHandleForReading
            guard let output, let errorOutput,
                fcntl(output.fileDescriptor, F_SETFL, O_NONBLOCK) == 0,
                fcntl(errorOutput.fileDescriptor, F_SETFL, O_NONBLOCK) == 0
            else { throw UsageProviderError.unavailable("Could not open the CLI output pipes.") }
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = outgoing
            process.standardError = errPipe
            try process.run()
            try? outgoing.fileHandleForWriting.close()
            try? errPipe.fileHandleForWriting.close()
            return
        }
        errorOutput = nil
        process.standardError = FileHandle.nullDevice
        let incoming = interactive ? Pipe() : nil
        let outgoing = interactive ? Pipe() : nil
        input = incoming?.fileHandleForWriting
        output = outgoing?.fileHandleForReading
        if let input, let output {
            guard fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1) == 0,
                fcntl(input.fileDescriptor, F_SETFL, O_NONBLOCK) == 0,
                fcntl(output.fileDescriptor, F_SETFL, O_NONBLOCK) == 0
            else { throw UsageProviderError.unavailable("Could not open the sign-in connection.") }
        }
        process.standardInput = incoming.map { $0 as Any } ?? FileHandle.nullDevice
        process.standardOutput = outgoing.map { $0 as Any } ?? FileHandle.nullDevice
        try process.run()
    }

    var pid: Int32 { process.processIdentifier }

    @concurrent
    static func withProcess<T: Sendable>(
        _ executable: URL, _ arguments: [String], in directory: URL, env: [String: String],
        timeout: Duration, interactive: Bool = false, captureOutput: Bool = false,
        operation: @Sendable (AccountCLI) async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let child = try AccountCLI(executable, arguments, directory: directory, env: env,
                                   timeout: timeout, interactive: interactive, captureOutput: captureOutput)
        do {
            let result = try await withTaskCancellationHandler {
                try await operation(child)
            } onCancel: {
                child.terminate()
            }
            await child.stop()
            try Task.checkCancellation()
            return result
        } catch {
            await child.stop()
            throw error
        }
    }

    static func run(
        _ executable: URL, _ arguments: [String], in directory: URL, env: [String: String],
        timeout: Duration = .seconds(300)
    ) async throws {
        try await withProcess(executable, arguments, in: directory, env: env, timeout: timeout) { child in
            while child.process.isRunning { try await child.pause() }
            try Task.checkCancellation()
            guard child.process.terminationStatus == 0 else {
                throw UsageProviderError.needsAuth("The vendor CLI could not complete the request.")
            }
        }
    }

    static func capture(
        _ executable: URL, _ arguments: [String], in directory: URL, env: [String: String],
        timeout: Duration = .seconds(30), maxStdoutBytes: Int = 256 * 1024, maxStderrBytes: Int = 16 * 1024
    ) async throws -> CaptureResult {
        try await withProcess(
            executable, arguments, in: directory, env: env, timeout: timeout, captureOutput: true
        ) { child in
            guard let outHandle = child.output, let errHandle = child.errorOutput else {
                throw UsageProviderError.unavailable("Could not open the CLI output pipes.")
            }
            var stdoutData = Data()
            var stderrData = Data()
            var stdoutEOF = false
            var stderrEOF = false
            var buffer = [UInt8](repeating: 0, count: 8192)

            func drain(
                _ handle: FileHandle, into storage: inout Data, eof: inout Bool,
                limit: Int, throwOnOverflow: Bool
            ) throws -> Bool {
                if eof { return false }
                var progressed = false
                while true {
                    let count = buffer.withUnsafeMutableBytes {
                        Darwin.read(handle.fileDescriptor, $0.baseAddress, $0.count)
                    }
                    if count > 0 {
                        progressed = true
                        if throwOnOverflow, storage.count + count > limit {
                            throw UsageProviderError.badResponse("The local CLI reply was too large.")
                        }
                        if storage.count < limit {
                            let take = min(count, limit - storage.count)
                            storage.append(contentsOf: buffer.prefix(take))
                        }
                    } else if count == 0 {
                        eof = true
                        return progressed
                    } else if errno == EINTR {
                        continue
                    } else if errno == EAGAIN || errno == EWOULDBLOCK {
                        return progressed
                    } else {
                        eof = true
                        return progressed
                    }
                }
            }

            while true {
                try child.checkDeadline()
                let outProgress = try drain(
                    outHandle, into: &stdoutData, eof: &stdoutEOF, limit: maxStdoutBytes, throwOnOverflow: true
                )
                let errProgress = try drain(
                    errHandle, into: &stderrData, eof: &stderrEOF, limit: maxStderrBytes, throwOnOverflow: false
                )
                if !child.process.isRunning && stdoutEOF && stderrEOF {
                    break
                }
                if !outProgress && !errProgress {
                    try await child.pause()
                }
            }
            child.process.waitUntilExit()
            try Task.checkCancellation()
            return CaptureResult(status: child.process.terminationStatus, stdout: stdoutData, stderr: stderrData)
        }
    }

    func initialize() async throws {
        let response = try await request(id: 1, method: "initialize", params: ["protocolVersion": 1, "clientCapabilities": [:]])
        guard response["error"] == nil, response["result"] != nil else {
            throw UsageProviderError.badResponse("Antigravity could not initialize its local connection.")
        }
    }

    func request(id: Int, method: String, params: [String: Any]) async throws -> [String: Any] {
        let message = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": id, "method": method, "params": params,
        ]) + Data([10])
        guard let input, let output else {
            throw UsageProviderError.badResponse("The local connection is unavailable.")
        }
        try input.write(contentsOf: message)
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            try checkDeadline()
            while let newline = pending.firstIndex(of: 10) {
                let line = Data(pending[..<newline])
                pending.removeSubrange(...newline)
                if let reply = try? ProviderJSON.object(line), reply["id"] as? Int == id {
                    return reply
                }
            }
            let count = buffer.withUnsafeMutableBytes { Darwin.read(output.fileDescriptor, $0.baseAddress, $0.count) }
            if count > 0 {
                pending.append(contentsOf: buffer.prefix(count))
                guard pending.count <= 256 * 1024 else {
                    throw UsageProviderError.badResponse("The local CLI reply was too large.")
                }
            } else if count < 0, errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR {
                try await pause()
            } else {
                throw UsageProviderError.unavailable("The local CLI closed its connection.")
            }
        }
    }

    private func checkDeadline() throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else {
            throw UsageProviderError.unavailable("The vendor CLI timed out. Try again.")
        }
    }

    private func pause() async throws {
        try checkDeadline()
        try await Task.sleep(for: .milliseconds(25))
    }

    private func terminate() {
        if process.isRunning { process.terminate() }
    }

    private func stop() async {
        try? input?.close()
        try? output?.close()
        try? errorOutput?.close()
        guard process.isRunning else { return }
        terminate()
        await Task.detached {
            let termDeadline = ContinuousClock.now + .milliseconds(250)
            while self.process.isRunning, ContinuousClock.now < termDeadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
            if self.process.isRunning { kill(self.pid, SIGKILL) }
            let killDeadline = ContinuousClock.now + .milliseconds(500)
            while self.process.isRunning, ContinuousClock.now < killDeadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
        }.value
    }
}
