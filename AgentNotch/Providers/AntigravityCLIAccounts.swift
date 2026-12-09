import AppKit
import Darwin
import Foundation
import Observation
import Security

/// App-owned connections. Only Google's CLI reads and writes their credential contents.
nonisolated struct AntigravityCLIProfile: Codable, Sendable, Identifiable, Equatable {
    let id: UUID
    var name: String
    var key: String { "profile:\(id.uuidString.lowercased())" }
}

nonisolated enum AntigravityCLI {
    static let profilesKey = "antigravityCLIProfiles.v1"
    static let maxProfiles = 8
    static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Agent Notch Plus/Antigravity", isDirectory: true)
    }

    static func profiles(defaults: UserDefaults = .standard) -> [AntigravityCLIProfile] {
        guard let data = defaults.data(forKey: profilesKey), data.count <= 16_384,
              let profiles = try? JSONDecoder().decode([AntigravityCLIProfile].self, from: data),
              profiles.count <= maxProfiles,
              Set(profiles.map(\.id)).count == profiles.count,
              profiles.allSatisfy({ !$0.name.isEmpty && $0.name.utf8.count <= 128 && !$0.name.contains(where: \.isNewline) }) else { return [] }
        return profiles
    }

    static func profileID(_ key: String?) -> UUID? {
        guard let key, key.hasPrefix("profile:"),
              let id = UUID(uuidString: String(key.dropFirst(8))),
              key == "profile:\(id.uuidString.lowercased())" else { return nil }
        return id
    }

    static func executable() throws -> URL {
        #if AGENTNOTCH_DEMO
        throw UsageProviderError.unavailable("Sign-in is unavailable in the demo")
        #else
        let paths = AntigravityDiscovery.defaultSignedExecutables.reversed() + [
            URL(fileURLWithPath: "/opt/homebrew/bin/agy"), URL(fileURLWithPath: "/usr/local/bin/agy")
        ]
        for path in paths {
            let url = path.resolvingSymlinksInPath()
            if trustedExecutable(url) { return url }
        }
        throw UsageProviderError.unavailable("Install the official Antigravity CLI to sign in")
        #endif
    }

    static func trustedExecutable(_ url: URL) -> Bool {
        guard FileManager.default.isExecutableFile(atPath: url.path) else { return false }
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let rule = AntigravityDiscovery.googleCLIRequirement
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess,
              let code,
              SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
              let requirement,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures), requirement) == errSecSuccess
        else { return false }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let flags = (info as? [String: Any])?[kSecCodeInfoFlags as String] as? UInt32 else { return false }
        return (flags & 0x0001_0000) != 0 && (flags & 0x0000_0002) == 0
    }

    /// An isolated HOME is passed only to this child. The app and other tools keep their own homes.
    static func environment(home: URL) -> [String: String] {
        var env = ["HOME": home.path, "GEMINI_HOME": home.appendingPathComponent(".gemini").path,
                   "XDG_CONFIG_HOME": home.appendingPathComponent(".config").path,
                   "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "BROWSER": "/usr/bin/false",
                   "LANG": "en_US.UTF-8", "TERM": "dumb"]
        if let temp = ProcessInfo.processInfo.environment["TMPDIR"] { env["TMPDIR"] = temp }
        return env
    }

    static func prepareHome(_ id: UUID, root: URL = root) throws -> URL {
        let home = root.appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
        guard home.resolvingSymlinksInPath().standardizedFileURL == home.standardizedFileURL,
              root.resolvingSymlinksInPath().standardizedFileURL == root.standardizedFileURL else {
            throw UsageProviderError.unavailable("Account storage is not a private local directory")
        }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        // Never follow a substituted profile or root into another account's files.
        guard home.resolvingSymlinksInPath().standardizedFileURL == home.standardizedFileURL,
              root.resolvingSymlinksInPath().standardizedFileURL == root.standardizedFileURL else {
            throw UsageProviderError.unavailable("Account storage is not a private local directory")
        }
        for path in [root, home] {
            let attributes = try FileManager.default.attributesOfItem(atPath: path.path)
            guard (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
                  attributes[.type] as? FileAttributeType == .typeDirectory else {
                throw UsageProviderError.unavailable("Account storage is not owned by this user")
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
        }
        return home
    }

    static func loginURL(in output: String) -> URL? {
        for raw in output.split(whereSeparator: \.isWhitespace) where raw.hasPrefix("https://") {
            guard let url = URL(string: String(raw)), url.scheme == "https", url.host == "accounts.google.com",
                  url.user == nil, url.password == nil, url.port == nil, url.fragment == nil,
                  ["/o/oauth2/v2/auth", "/o/oauth2/auth"].contains(url.path) else { continue }
            return url
        }
        return nil
    }

    static func parseUsage(_ data: Data, profile: AntigravityCLIProfile, now: Date = Date()) throws -> ProviderSnapshot {
        let envelope = try JSONDecoder().decode(Usage.self, from: data)
        guard envelope.status == "SUCCESS", envelope.num_turns == 0, envelope.command.name == "usage" else {
            throw UsageProviderError.badResponse("Antigravity did not return quota data")
        }
        var windows: [LimitWindow] = []
        for group in envelope.command.data.groups {
            for bucket in group.buckets {
                guard bucket.remaining_fraction.isFinite, (0...1).contains(bucket.remaining_fraction),
                      !bucket.id.isEmpty, bucket.id.utf8.count <= 256,
                      bucket.name.utf8.count <= 256, group.name.utf8.count <= 256,
                      !windows.contains(where: { $0.id == bucket.id }) else { continue }
                let span: LimitWindow.Span? = bucket.window == "weekly" ? .weekly : bucket.window == "5h" ? .session : nil
                let pool = group.name.lowercased().contains("gemini") ? nil : group.name
                windows.append(LimitWindow(id: bucket.id, label: bucket.name,
                                           usedFraction: 1 - bucket.remaining_fraction,
                                           resetsAt: bucket.reset_time.flatMap(JSONDate.parse), span: span, pool: pool))
            }
        }
        guard !windows.isEmpty else { throw UsageProviderError.unavailable("Antigravity limits are not available yet") }
        return ProviderSnapshot(id: .antigravity, account: profile.name, plan: nil, windows: windows,
                                fetchedAt: now, accountBinding: profile.key)
    }

    private struct Usage: Decodable {
        let status: String
        let num_turns: Int
        let command: Command
        struct Command: Decodable { let name: String; let data: Quota }
        struct Quota: Decodable { let groups: [Group] }
        struct Group: Decodable { let name: String; let buckets: [Bucket] }
        struct Bucket: Decodable {
            let id: String; let name: String; let window: String
            let remaining_fraction: Double; let reset_time: String?
        }
    }

    @concurrent static func readings(matching key: String?, receive: @escaping @Sendable (ProviderSnapshot) async -> Void) async {
        let profiles = profiles()
        guard !profiles.isEmpty, let executable = try? executable() else { return }
        await readings(profiles: profiles, matching: key, executable: executable, root: root,
                       stillActive: { self.profiles().contains($0) }, receive: receive)
    }

    static func readings(profiles: [AntigravityCLIProfile], matching key: String?, executable: URL, root: URL,
                         stillActive: @escaping @Sendable (AntigravityCLIProfile) -> Bool,
                         receive: @escaping @Sendable (ProviderSnapshot) async -> Void) async {
        await withTaskGroup(of: ProviderSnapshot?.self) { group in
            var pending = profiles.prefix(maxProfiles).filter { key == nil || $0.key == key }.makeIterator()
            for _ in 0..<4 {
                if let profile = pending.next() {
                    group.addTask { await reading(profile, executable: executable, root: root, stillActive: stillActive) }
                }
            }
            while let snapshot = await group.next() {
                if !Task.isCancelled, let snapshot { await receive(snapshot) }
                if !Task.isCancelled, let profile = pending.next() {
                    group.addTask { await reading(profile, executable: executable, root: root, stillActive: stillActive) }
                }
            }
        }
    }

    private static func reading(_ profile: AntigravityCLIProfile, executable: URL, root: URL,
                                stillActive: @Sendable (AntigravityCLIProfile) -> Bool) async -> ProviderSnapshot? {
        do {
            let home = try prepareHome(profile.id, root: root)
            let command = AntigravityCLICommand()
            let data = try await command.run(executable: executable, arguments: ["usage", "--json"], home: home, timeout: 30)
            guard !Task.isCancelled, stillActive(profile) else { return nil }
            return try parseUsage(data, profile: profile)
        } catch { return nil }
    }
}

/// Bounded, cancellable official CLI invocation. Output never goes to logs or disk.
nonisolated final class AntigravityCLICommand: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var input: FileHandle?
    private var submitted = false

    func cancel() { lock.withLock { cancelled = true } }
    func submit(_ code: String) throws {
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty, code.utf8.count <= 8192, !code.contains(where: \.isNewline) else {
            throw UsageProviderError.badResponse("Paste the code or URL returned by Google")
        }
        try lock.withLock {
            guard !cancelled, !submitted, let input else { throw CancellationError() }
            try input.write(contentsOf: Data((code + "\n").utf8))
            submitted = true
            try input.close()
            self.input = nil
        }
    }

    func run(executable: URL, arguments: [String], home: URL, timeout: TimeInterval,
             progress: @escaping @Sendable (String) -> Void = { _ in }) async throws -> Data {
        try await withTaskCancellationHandler {
            try await Task.detached { try self.runBlocking(executable: executable, arguments: arguments,
                                                           home: home, timeout: timeout, progress: progress) }.value
        } onCancel: { self.cancel() }
    }

    private func runBlocking(executable: URL, arguments: [String], home: URL, timeout: TimeInterval,
                             progress: @Sendable (String) -> Void) throws -> Data {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = AntigravityCLI.environment(home: home)
        process.currentDirectoryURL = home
        let output = Pipe(), stdin = Pipe()
        process.standardOutput = output
        process.standardError = arguments == ["usage", "--json"] ? FileHandle.nullDevice : output
        process.standardInput = stdin
        guard fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw UsageProviderError.unavailable("Could not start Antigravity")
        }
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        let handle = output.fileHandleForReading
        let fd = handle.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) >= 0 else {
            throw UsageProviderError.unavailable("Could not start Antigravity")
        }
        defer { try? handle.close(); lock.withLock { try? input?.close(); input = nil } }
        guard !lock.withLock({ cancelled }) else { throw CancellationError() }
        try process.run()
        lock.withLock { input = stdin.fileHandleForWriting }
        if arguments == ["usage", "--json"] { try? stdin.fileHandleForWriting.close() }
        let deadline = Date().addingTimeInterval(timeout)
        var result = Data(), eof = false
        var bytes = [UInt8](repeating: 0, count: 16_384)
        while !eof, Date() < deadline, !lock.withLock({ cancelled }), result.count <= 2 * 1024 * 1024 {
            var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            if poll(&event, 1, 100) > 0 {
                let count = Darwin.read(fd, &bytes, bytes.count)
                if count > 0 {
                    result.append(contentsOf: bytes.prefix(count))
                    if arguments != ["usage", "--json"], result.count <= 16_384 {
                        progress(String(decoding: result, as: UTF8.self))
                    }
                } else if count == 0 { eof = true }
            }
        }
        if !eof || process.isRunning {
            if !eof, process.isRunning { process.terminate() }
            _ = exited.wait(timeout: .now() + 2)
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            if process.isRunning { _ = exited.wait(timeout: .now() + 0.5) }
        }
        guard !lock.withLock({ cancelled }) else { throw CancellationError() }
        guard eof, !process.isRunning, result.count <= 2 * 1024 * 1024, process.terminationStatus == 0 else {
            throw UsageProviderError.unavailable("Antigravity could not complete this request. Try signing in again.")
        }
        return result
    }
}

@MainActor @Observable
final class AntigravitySignIn {
    private(set) var busy = false
    private(set) var authorizationURL: URL?
    private(set) var error: LocalizedStringResource?
    private(set) var codeSubmitted = false
    private var command: AntigravityCLICommand?
    private var task: Task<Void, Never>?
    private let defaults: UserDefaults
    private let root: URL
    private let executable: () throws -> URL
    private let timeout: TimeInterval

    init(defaults: UserDefaults = .standard, root: URL = AntigravityCLI.root,
         timeout: TimeInterval = 300, executable: @escaping () throws -> URL = AntigravityCLI.executable) {
        self.defaults = defaults; self.root = root; self.timeout = timeout; self.executable = executable
    }

    private enum CompletionError: Error { case rejected }

    func start(name: String, onSuccess: @escaping (AntigravityCLIProfile) -> Bool) {
        guard !busy else { return }
        let profiles = AntigravityCLI.profiles(defaults: defaults)
        guard profiles.count < AntigravityCLI.maxProfiles else { error = "Remove an account before adding another"; return }
        var label = name.trimmingCharacters(in: .whitespacesAndNewlines).filter { char in
            char.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
        }
        while label.utf8.count > 128 { label.removeLast() }
        let profile = AntigravityCLIProfile(id: UUID(), name: label.isEmpty ? "Google account \(profiles.count + 1)" : label)
        busy = true; error = nil; authorizationURL = nil; codeSubmitted = false
        let command = AntigravityCLICommand()
        self.command = command
        task = Task { [weak self] in
            guard let self else { return }
            var home: URL?
            var saved = false
            defer {
                if !saved, let home { try? FileManager.default.removeItem(at: home) }
            }
            do {
                let executable = try self.executable()
                let directory = try AntigravityCLI.prepareHome(profile.id, root: self.root)
                home = directory
                _ = try await command.run(executable: executable, arguments: ["acp", "--login"], home: directory, timeout: self.timeout) { [weak self] output in
                    guard let url = AntigravityCLI.loginURL(in: output) else { return }
                    Task { @MainActor [weak self] in
                        guard let self, self.command === command, self.task?.isCancelled == false else { return }
                        self.authorizationURL = url
                    }
                }
                try Task.checkCancellation()
                var current = AntigravityCLI.profiles(defaults: self.defaults)
                guard current.count < AntigravityCLI.maxProfiles else { throw CancellationError() }
                current.append(profile)
                let metadata = try JSONEncoder().encode(current)
                guard onSuccess(profile) else { throw CompletionError.rejected }
                self.defaults.set(metadata, forKey: AntigravityCLI.profilesKey)
                saved = true
            } catch CompletionError.rejected {
                self.error = "Could not add this account. Enable Antigravity usage access and make room in the account list, then try again."
            } catch is CancellationError { } catch {
                self.error = "Sign-in did not finish. Check that the official Antigravity CLI is installed, then try again."
            }
            if self.command === command { self.busy = false; self.authorizationURL = nil; self.command = nil; self.task = nil }
        }
    }

    func submit(_ code: String) {
        do { try command?.submit(code); codeSubmitted = true; error = nil }
        catch { self.error = "Paste the code or URL returned by Google" }
    }
    func cancel() { task?.cancel(); command?.cancel(); authorizationURL = nil }
}
