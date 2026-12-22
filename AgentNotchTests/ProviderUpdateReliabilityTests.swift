import Foundation
import Synchronization
import Testing
@testable import AgentNotch

/// Signed-out vs expired Claude, the Keychain tool's modification-date gate, scheduled cadence,
/// wake and network recovery, Antigravity endpoint reuse and deduplication, and Codex CLI renewal.
/// Everything here is synthetic: no real Keychain item, account, auth file, or network is used.
@MainActor
struct ProviderUpdateReliabilityTests {
    // MARK: - Fixtures

    nonisolated final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = Date(timeIntervalSince1970: 1_800_000_000)
        var now: Date { lock.withLock { value } }
        func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
    }

    /// Runs scripted outcomes in order; an empty script succeeds. Readings are stamped with the fake clock.
    nonisolated final class Scripted: UsageProvider, @unchecked Sendable {
        let slot: AccountSlotID
        let clock: Clock
        private let lock = NSLock()
        private var queue: [UsageProviderError?] = []
        private var count = 0
        var id: ProviderID { slot.vendor }
        var calls: Int { lock.withLock { count } }

        init(_ slot: AccountSlotID, clock: Clock) {
            self.slot = slot
            self.clock = clock
        }

        func script(_ outcomes: [UsageProviderError?]) { lock.withLock { queue = outcomes } }

        func fetch() async throws -> ProviderSnapshot {
            let next: UsageProviderError? = lock.withLock {
                count += 1
                return queue.isEmpty ? nil : queue.removeFirst()
            }
            if let next { throw next }
            return ProviderSnapshot(
                id: slot.vendor, account: nil, plan: nil,
                windows: [LimitWindow(id: "session", label: "Current session", usedFraction: 0.4, resetsAt: nil)],
                fetchedAt: clock.now)
        }
    }

    private func isolated(_ vendor: ProviderID) -> AccountSlotID {
        AccountSlotID(rawValue: "\(vendor.rawValue):\(UUID().uuidString.lowercased())")!
    }

    private func settle(_ store: UsageStore) async {
        for _ in 0..<400 where store.isRefreshing { try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<200 {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    nonisolated private static func describe(_ error: Error) -> String {
        switch error as? UsageProviderError {
        case .needsAuth(let message): "needsAuth:\(message)"
        case .authenticationRejected(let message): "rejected:\(message)"
        case .unavailable(let message): "unavailable:\(message)"
        case .badResponse(let message): "badResponse:\(message)"
        case .rateLimited: "rateLimited"
        case nil: "other"
        }
    }

    /// The thrown error as "kind:message", or nil when nothing was thrown.
    nonisolated private static func failure(_ body: () throws -> Any?) -> String? {
        do {
            _ = try body()
            return nil
        } catch {
            return describe(error)
        }
    }

    nonisolated private static func failure(_ body: () async throws -> Any?) async -> String? {
        do {
            _ = try await body()
            return nil
        } catch {
            return describe(error)
        }
    }

    private static let signedOut = "rejected:Signed out in Claude Code. Run `claude auth login` to update your usage."
    private static let expired = "needsAuth:Existing sign-in was not found"

    private static func claudeRaw(token: String, expiresAt: String) -> Data {
        Data(#"{"claudeAiOauth":{"accessToken":"\#(token)","refreshToken":"drop","expiresAt":\#(expiresAt)}}"#.utf8)
    }

    // MARK: - Claude signed out vs expired

    @Test func signedOutClaudeShapesAreRejectedNotRenewable() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let signedOut: [Data] = [
            Self.claudeRaw(token: "", expiresAt: "1700003600000"),
            Self.claudeRaw(token: "synthetic", expiresAt: "0"),
            Self.claudeRaw(token: "synthetic", expiresAt: "null"),
            Data(#"{"claudeAiOauth":{}}"#.utf8),
            Data("{}".utf8),
            Data("not json".utf8),
        ]
        for raw in signedOut {
            do {
                _ = try KeychainCredentialSanitizer.sanitize(service: "Claude Code-credentials", raw: raw, now: now)
                Issue.record("signed-out record was accepted")
            } catch UsageProviderError.authenticationRejected(let message) {
                #expect(message == "Signed out in Claude Code. Run `claude auth login` to update your usage.")
            } catch {
                Issue.record("unexpected error: \(error)")
            }
        }
        let isolatedSlot = isolated(.claude)
        let isolatedService = "Claude Code-credentials-12345678"
        #expect(Keychain.registerIsolatedClaudeService(isolatedService, for: isolatedSlot))
        defer { Keychain.unregisterIsolatedClaudeService(for: isolatedSlot) }
        #expect(
            Self.failure {
                try KeychainCredentialSanitizer.sanitize(
                    service: isolatedService,
                    raw: Self.claudeRaw(token: "", expiresAt: "0"),
                    now: now
                )
            } == "rejected:Sign in to Claude in Settings to update your usage"
        )
        do {
            _ = try KeychainCredentialSanitizer.sanitize(
                service: "Claude Code-credentials", raw: Self.claudeRaw(token: "synthetic", expiresAt: "1699999999000"),
                now: now)
            Issue.record("expired token was accepted")
        } catch UsageProviderError.needsAuth(let message) {
            #expect(message == "Existing sign-in was not found")
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        let live = try? KeychainCredentialSanitizer.sanitize(
            service: "Claude Code-credentials", raw: Self.claudeRaw(token: "synthetic", expiresAt: "1700003600000"),
            now: now)
        #expect(live.map { !String(decoding: $0.payload, as: UTF8.self).contains("drop") } == true)
        #expect(ClaudeOAuthProvider.signedOutInClaudeCode == KeychainCredentialSanitizer.claudeSignedOutMessage)
    }

    @Test func expiredKeepsDatedReadingButSignedOutShowsPrompt() async {
        let clock = Clock()
        let claude = Scripted(.primary(.claude), clock: clock)
        let store = UsageStore(
            providers: [claude], enabledProviders: [.claude], revokeCredential: { _ in }, now: { clock.now })
        store.refresh(.claude)
        await settle(store)
        let reading = store.status(for: .claude).snapshot
        #expect(reading != nil)

        claude.script([.needsAuth("Existing sign-in was not found")])
        store.refresh(.claude)
        await settle(store)
        #expect(store.status(for: .claude).snapshot == reading)
        #expect(store.status(for: .claude).isStale)
        #expect(store.awaitingOwnerTool.contains(.claude))

        claude.script([.authenticationRejected(KeychainCredentialSanitizer.claudeSignedOutMessage)])
        store.refresh(.claude)
        await settle(store)
        #expect(store.status(for: .claude) == .needsAuth(KeychainCredentialSanitizer.claudeSignedOutMessage))
        #expect(!store.awaitingOwnerTool.contains(.claude))
    }

    // MARK: - Keychain tool modification-date gate

    nonisolated final class ToolProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var _toolCalls = 0
        private var _modified: Date? = Date(timeIntervalSince1970: 1_700_000_000)
        private var _toolData: Data?
        private var _approved = true
        var now = Date(timeIntervalSince1970: 1_700_000_000)

        var toolCalls: Int { lock.withLock { _toolCalls } }
        var modified: Date? {
            get { lock.withLock { _modified } }
            set { lock.withLock { _modified = newValue } }
        }
        var toolData: Data? {
            get { lock.withLock { _toolData } }
            set { lock.withLock { _toolData = newValue } }
        }

        func reader() -> KeychainAccessReader {
            KeychainAccessReader(
                isApproved: { $0 == .claude },
                isRefused: { _ in false },
                setRefused: { _, _ in },
                directRead: { _, _, _, allowPrompt in
                    allowPrompt ? .missing : .interactionRefused
                },
                resolveAccount: { _ in .unique("synthetic-account") },
                isKeychainUnlocked: { true },
                toolRead: { [self] _, _ in
                    lock.withLock {
                        _toolCalls += 1
                        return _toolData
                    }
                },
                now: { [self] in now },
                itemModificationDate: { [self] _, account, _ in
                    #expect(account == "synthetic-account")
                    return modified
                }
            )
        }
    }

    private func read(_ reader: KeychainAccessReader) throws -> Data? {
        try reader.data(service: "Claude Code-credentials", account: nil, dataProtection: false)
    }

    @Test func unchangedSignedOutItemDoesNotRespawnSecurityTool() throws {
        let probe = ToolProbe()
        probe.toolData = Self.claudeRaw(token: "", expiresAt: "0")
        let reader = probe.reader()
        for _ in 0..<5 {
            #expect(Self.failure { try read(reader) } == Self.signedOut)
        }
        #expect(probe.toolCalls == 1)
        #expect(reader.hasFailedToolRead(service: "Claude Code-credentials"))

        // A poll's own needsAuth drops only the RAM session. The gate stays.
        reader.sessions.discard(service: "Claude Code-credentials")
        #expect(throws: UsageProviderError.self) { try read(reader) }
        #expect(probe.toolCalls == 1)

        // Claude Code rewrites the item when the user signs in: the tool runs again and the gate clears.
        probe.modified = Date(timeIntervalSince1970: 1_700_000_500)
        probe.toolData = Self.claudeRaw(token: "renewed", expiresAt: "1700003600000")
        let data = try #require(try read(reader))
        #expect(String(decoding: data, as: UTF8.self).contains("renewed"))
        #expect(!String(decoding: data, as: UTF8.self).contains("drop"))
        #expect(probe.toolCalls == 2)
        #expect(!reader.hasFailedToolRead(service: "Claude Code-credentials"))
    }

    @Test func expiredItemIsGatedUntilClickOrForegroundGrant() throws {
        let probe = ToolProbe()
        probe.toolData = Self.claudeRaw(token: "synthetic", expiresAt: "1699999999000")
        let reader = probe.reader()
        #expect(Self.failure { try read(reader) } == Self.expired)
        #expect(Self.failure { try read(reader) } == Self.expired)
        #expect(probe.toolCalls == 1)

        reader.clearFailedToolRead(service: "Claude Code-credentials")
        #expect(throws: UsageProviderError.self) { try read(reader) }
        #expect(probe.toolCalls == 2)

        // A foreground grant always re-probes. Its own read here finds nothing, which is fine.
        #expect(throws: UsageProviderError.self) { try reader.requestForeground(service: "Claude Code-credentials") }
        #expect(!reader.hasFailedToolRead(service: "Claude Code-credentials"))
        #expect(throws: UsageProviderError.self) { try read(reader) }
        #expect(probe.toolCalls == 3)
    }

    @Test func unknownModificationDateOrToolFailureNeverGates() {
        let probe = ToolProbe()
        probe.modified = nil
        probe.toolData = Self.claudeRaw(token: "", expiresAt: "0")
        let reader = probe.reader()
        for _ in 0..<3 { #expect(throws: UsageProviderError.self) { try read(reader) } }
        #expect(probe.toolCalls == 3)

        // A tool that returns nothing (timeout, refusal) is not a sanitization failure and is not remembered.
        let other = ToolProbe()
        other.toolData = nil
        let second = other.reader()
        for _ in 0..<3 { #expect(throws: UsageProviderError.self) { try read(second) } }
        #expect(other.toolCalls == 3)
        #expect(!second.hasFailedToolRead(service: "Claude Code-credentials"))
    }

    // MARK: - Scheduled cadence

    @Test func minimumScheduledIntervalsPerProvider() {
        #expect(UsageStore.refreshInterval == 60)
        #expect(UsageStore.minimumScheduledInterval(for: .primary(.claude)) == 150)
        #expect(UsageStore.minimumScheduledInterval(for: isolated(.claude)) == 150)
        #expect(UsageStore.minimumScheduledInterval(for: isolated(.antigravity)) == 180)
        #expect(UsageStore.minimumScheduledInterval(for: .primary(.antigravity)) == 60)
        #expect(UsageStore.minimumScheduledInterval(for: .primary(.codex)) == 60)
        #expect(UsageStore.minimumScheduledInterval(for: isolated(.codex)) == 60)
        #expect(UsageStore.minimumScheduledInterval(for: .primary(.grokBuild)) == 60)
    }

    @Test func scheduledClaudePollWaitsOutAnthropicWindowButClicksDoNot() async {
        let clock = Clock()
        let claude = Scripted(.primary(.claude), clock: clock)
        let codex = Scripted(.primary(.codex), clock: clock)
        let store = UsageStore(
            providers: [claude, codex], enabledProviders: [.claude, .codex], now: { clock.now })
        store.refreshAll()
        await settle(store)
        #expect(claude.calls == 1 && codex.calls == 1)

        clock.advance(60)
        store.refreshAll(scheduled: true)
        await settle(store)
        #expect(claude.calls == 1)
        #expect(codex.calls == 2)

        clock.advance(60)
        store.refreshAll(scheduled: true)
        await settle(store)
        #expect(claude.calls == 1)
        #expect(codex.calls == 3)

        clock.advance(60)
        store.refreshAll(scheduled: true)
        await settle(store)
        #expect(claude.calls == 2)

        // Direct and manual refreshes stay immediate.
        clock.advance(5)
        store.refresh(.claude)
        await settle(store)
        #expect(claude.calls == 3)
        store.refresh(.claude, manual: true)
        await settle(store)
        #expect(claude.calls == 4)
    }

    @Test func scheduledPollsOfAFailingStaleReadingAreNotGated() async {
        let clock = Clock()
        let claude = Scripted(.primary(.claude), clock: clock)
        let store = UsageStore(providers: [claude], enabledProviders: [.claude], now: { clock.now })
        store.refresh(.claude)
        await settle(store)
        claude.script([.badResponse("request failed"), .badResponse("request failed")])
        clock.advance(1)
        store.refresh(.claude)
        await settle(store)
        #expect(store.status(for: .claude).isStale)
        clock.advance(60)
        store.refresh(.primary(.claude), scheduled: true)
        await settle(store)
        #expect(claude.calls == 3)
    }

    @Test func failingIsolatedAntigravitySpawnsAtMostEveryThreeMinutes() async {
        let clock = Clock()
        let slot = isolated(.antigravity)
        let antigravity = Scripted(slot, clock: clock)
        antigravity.script(Array(repeating: .unavailable("Antigravity usage is unavailable."), count: 10))
        let store = UsageStore(providers: [antigravity], now: { clock.now }, enabledSlots: [slot])
        store.refreshAll(scheduled: true)
        await settle(store)
        #expect(antigravity.calls == 1)
        for _ in 0..<2 {
            clock.advance(60)
            store.refreshAll(scheduled: true)
            await settle(store)
        }
        #expect(antigravity.calls == 1)
        clock.advance(60)
        store.refreshAll(scheduled: true)
        await settle(store)
        #expect(antigravity.calls == 2)
        // A click is never gated.
        store.refresh(slot, manual: true)
        await settle(store)
        #expect(antigravity.calls == 3)
    }

    // MARK: - Wake and network recovery

    @Test func wakeRetriesOneTransientFailureQuickly() async {
        let clock = Clock()
        let codex = Scripted(.primary(.codex), clock: clock)
        codex.script([.badResponse("request failed"), .badResponse("request failed")])
        let store = UsageStore(providers: [codex], enabledProviders: [.codex], now: { clock.now })
        store.wakeRetryDelay = 0.02
        store.handleWake()
        await waitUntil { codex.calls >= 2 && !store.isRefreshing }
        #expect(codex.calls == 2)
        // Only one retry per wake, even though the retry failed too.
        try? await Task.sleep(nanoseconds: 150_000_000)
        #expect(codex.calls == 2)
        #expect(store.status(for: .codex) == .failed("request failed"))

        // Outside the wake window a transient failure waits for the next poll.
        codex.script([.badResponse("request failed")])
        clock.advance(UsageStore.wakeRecoveryWindow + 1)
        store.refresh(.codex)
        await settle(store)
        try? await Task.sleep(nanoseconds: 150_000_000)
        #expect(codex.calls == 3)
    }

    @Test func wakeDoesNotRetrySignInOrRateLimitFailures() async {
        #expect(UsageStore.isTransientFailure(UsageProviderError.badResponse("request failed")))
        #expect(UsageStore.isTransientFailure(UsageProviderError.unavailable("x")))
        #expect(UsageStore.isTransientFailure(URLError(.notConnectedToInternet)))
        #expect(!UsageStore.isTransientFailure(UsageProviderError.needsAuth("x")))
        #expect(!UsageStore.isTransientFailure(UsageProviderError.authenticationRejected("x")))
        #expect(!UsageStore.isTransientFailure(UsageProviderError.rateLimited(retryAfter: nil)))
        #expect(!UsageStore.isTransientFailure(CancellationError()))

        let clock = Clock()
        let codex = Scripted(.primary(.codex), clock: clock)
        codex.script([.needsAuth("Sign in")])
        let store = UsageStore(
            providers: [codex], enabledProviders: [.codex], revokeCredential: { _ in }, now: { clock.now })
        store.wakeRetryDelay = 0.02
        store.handleWake()
        await settle(store)
        try? await Task.sleep(nanoseconds: 150_000_000)
        #expect(codex.calls == 1)
    }

    @Test func networkReturnRefreshesOnlyStaleOrFailedAccounts() async {
        let clock = Clock()
        let codex = Scripted(.primary(.codex), clock: clock)
        let grok = Scripted(.primary(.grokBuild), clock: clock)
        let store = UsageStore(providers: [codex, grok], enabledProviders: [.codex, .grokBuild], now: { clock.now })
        store.networkRecoveryDelay = 0.02
        codex.script([.badResponse("request failed")])
        store.refreshAll()
        await settle(store)
        #expect(store.status(for: .codex) == .failed("request failed"))
        #expect(store.status(for: .grokBuild).isStale == false)

        // The first path update is the launch state, not a reconnect.
        store.networkPathChanged(satisfied: true)
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(codex.calls == 1)

        store.networkPathChanged(satisfied: false)
        store.networkPathChanged(satisfied: true)
        store.networkPathChanged(satisfied: false)
        store.networkPathChanged(satisfied: true)
        await waitUntil { codex.calls == 2 && !store.isRefreshing }
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(codex.calls == 2)
        #expect(grok.calls == 1)
        #expect(store.status(for: .codex).snapshot != nil)
    }

    @Test func wakeRetryIsCancelledAfterSuccessAndNetworkDropCancelsRecovery() async {
        let clock = Clock()
        let claude = Scripted(.primary(.claude), clock: clock)
        let store = UsageStore(providers: [claude], enabledProviders: [.claude], now: { clock.now })
        store.wakeRetryDelay = 0.08
        store.networkRecoveryDelay = 0.02

        // Wake fails transiently (schedules 80ms retry), then network reconnect succeeds at 20ms.
        // The pending wake retry must be cancelled so Claude is not polled a third time 60ms later.
        claude.script([.badResponse("request failed"), nil])
        store.networkPathChanged(satisfied: false)
        store.handleWake()
        await settle(store)
        #expect(claude.calls == 1)
        store.networkPathChanged(satisfied: true)
        await waitUntil { claude.calls == 2 && !store.isRefreshing }
        #expect(store.status(for: .claude).isStale == false)
        try? await Task.sleep(nanoseconds: 150_000_000)
        #expect(claude.calls == 2)

        // A false -> true -> false flap inside the debounce window must cancel the pending recovery.
        let codex = Scripted(.primary(.codex), clock: clock)
        codex.script([.badResponse("request failed")])
        let flapStore = UsageStore(providers: [codex], enabledProviders: [.codex], now: { clock.now })
        flapStore.networkRecoveryDelay = 0.06
        flapStore.refresh(.codex)
        await settle(flapStore)
        #expect(codex.calls == 1)
        flapStore.networkPathChanged(satisfied: false)
        flapStore.networkPathChanged(satisfied: true)
        flapStore.networkPathChanged(satisfied: false)
        try? await Task.sleep(nanoseconds: 120_000_000)
        #expect(codex.calls == 1)
    }

    // MARK: - Antigravity

    nonisolated private static let languageServer = "/Applications/Antigravity.app/Contents/Resources/Language Tools/language_server"

    nonisolated private static func status(_ email: String, remaining: Double = 0.5) -> Data {
        Data("""
        {"userStatus":{"email":"\(email)","cascadeModelConfigData":{"clientModelConfigs":[
        {"label":"Gemini","quotaInfo":{"remainingFraction":\(remaining)}}]}}}
        """.utf8)
    }

    /// One desktop language server (pid 42) with a CSRF token, listening on `ports`. No hub files.
    private func processDiscovery(ports: [Int]) -> AntigravityDiscovery {
        var discovery = AntigravityDiscovery()
        discovery.isExecutable = { _ in true }
        discovery.files = { _ in [] }
        discovery.alive = { $0 == 42 }
        discovery.signedExecutables = []
        discovery.run = { tool, args in
            if tool.contains("lsof") { return ports.map { "n127.0.0.1:\($0)" }.joined(separator: "\n") }
            if args.contains("pid=,comm=") { return "42 \(Self.languageServer)" }
            return "42 \(getuid()) \(Self.languageServer) --csrf_token synthetic"
        }
        return discovery
    }

    /// A Google-signed `agy` CLI (pid 43) that keeps its token in memory, listening on `ports`.
    private func cliDiscovery(ports: [Int]) -> AntigravityDiscovery {
        let agy = "/synthetic/bin/agy"
        var discovery = AntigravityDiscovery()
        discovery.isExecutable = { _ in true }
        discovery.files = { _ in [] }
        discovery.alive = { $0 == 43 }
        discovery.signedExecutables = [URL(fileURLWithPath: agy)]
        discovery.verifySignedProcess = { pid, _ in pid == 43 }
        discovery.run = { tool, args in
            if tool.contains("lsof") { return ports.map { "n127.0.0.1:\($0)" }.joined(separator: "\n") }
            if args.contains("pid=,comm=") { return "43 \(agy)" }
            return "43 \(getuid()) \(agy) acp"
        }
        return discovery
    }

    @Test func workingCLIPortIsTriedFirstSoTheHTTPSPortIsNotHitEveryPoll() async throws {
        let calls = Mutex<[String]>([])
        let provider = AntigravityProvider(discovery: cliDiscovery(ports: [4100, 4200])) { endpoint, method in
            calls.withLock { $0.append("\(endpoint.port):\(endpoint.plainHTTP):\(endpoint.token.isEmpty):\(method)") }
            // 4100 speaks only HTTPS, so plain HTTP gets an HTTP 400.
            guard endpoint.port == 4200 else { throw UsageProviderError.unavailable("Antigravity usage is unavailable") }
            return Self.status("cli@example.invalid")
        }
        #expect(try await provider.fetch().account == "cli@example.invalid")
        #expect(calls.withLock { $0 }.first == "4100:true:true:summary")
        #expect(provider.preferredEndpoint == AntigravityEndpoint(port: 4200, token: "", plainHTTP: true))

        calls.withLock { $0.removeAll() }
        #expect(try await provider.fetch().account == "cli@example.invalid")
        #expect(calls.withLock { $0 }.allSatisfy { $0.hasPrefix("4200:") })

        provider.resetManualBackoff()
        #expect(provider.preferredEndpoint == nil)
        calls.withLock { $0.removeAll() }
        _ = try await provider.fetch()
        #expect(calls.withLock { $0 }.first == "4100:true:true:summary")
    }

    @Test func workingTLSPortIsPreferredButTokenedPlainHTTPStillNeedsATLSFailure() async throws {
        let tls = Mutex<[String]>([])
        let provider = AntigravityProvider(discovery: processDiscovery(ports: [4100, 4200])) { endpoint, method in
            tls.withLock { $0.append("\(endpoint.port):\(endpoint.plainHTTP):\(method)") }
            guard endpoint.port == 4200, !endpoint.plainHTTP, method == .status else {
                throw UsageProviderError.unavailable("No quota")
            }
            return Self.status("desktop@example.invalid")
        }
        _ = try await provider.fetch()
        #expect(tls.withLock { $0 }.first == "4100:false:summary")
        tls.withLock { $0.removeAll() }
        _ = try await provider.fetch()
        #expect(tls.withLock { $0 } == ["4200:false:summary", "4200:false:status"])

        let plain = Mutex<[String]>([])
        let downgraded = AntigravityProvider(discovery: processDiscovery(ports: [4100])) { endpoint, method in
            plain.withLock { $0.append("\(endpoint.port):\(endpoint.plainHTTP):\(method)") }
            guard endpoint.plainHTTP else { throw URLError(.secureConnectionFailed) }
            return Self.status("desktop@example.invalid")
        }
        _ = try await downgraded.fetch()
        #expect(downgraded.preferredEndpoint == nil)
        plain.withLock { $0.removeAll() }
        _ = try await downgraded.fetch()
        #expect(plain.withLock { $0 }.first == "4100:false:summary")
    }

    @Test func primarySkipsServersSignedIntoAnAddedAccount() async throws {
        let registry = AntigravityAccountRegistry()
        let added = isolated(.antigravity)
        registry.register("  Added@Example.invalid ", for: added)
        registry.register("ignored@example.invalid", for: .primary(.antigravity))
        registry.register("ignored@example.invalid", for: isolated(.codex))
        #expect(registry.binding(for: added) == "added@example.invalid")
        #expect(!registry.isIsolatedBinding("ignored@example.invalid"))

        var provider = AntigravityProvider(discovery: processDiscovery(ports: [4100, 4200])) { endpoint, method in
            guard method == .status else { throw UsageProviderError.unavailable("No grouped quota") }
            return Self.status(endpoint.port == 4100 ? "added@example.invalid" : "primary@example.invalid")
        }
        provider.accountRegistry = registry
        #expect(try await provider.fetch().account == "primary@example.invalid")

        var onlyAdded = AntigravityProvider(discovery: processDiscovery(ports: [4100])) { _, method in
            guard method == .status else { throw UsageProviderError.unavailable("No grouped quota") }
            return Self.status("ADDED@example.invalid")
        }
        onlyAdded.accountRegistry = registry
        #expect(await Self.failure { try await onlyAdded.fetch() } == "needsAuth:" + AntigravityProvider.openAntigravityMessage)
        #expect(onlyAdded.preferredEndpoint == nil)

        registry.unregister(added)
        #expect(try await onlyAdded.fetch().account == "ADDED@example.invalid")
    }

    @Test func isolatedReadingRegistersAndRemovingTheSlotForgetsIt() async throws {
        let slot = isolated(.antigravity)
        let email = "\(UUID().uuidString.lowercased())@example.invalid"
        let provider = AntigravityProvider(slot: slot, isolatedDirectory: URL(fileURLWithPath: "/synthetic"),
                                           isolatedFetch: { _ in try AntigravityQuota.parse(Self.status(email), grouped: false) })
        let store = UsageStore(providers: [provider], enabledSlots: [slot])
        store.refresh(slot)
        await settle(store)
        #expect(AntigravityAccountRegistry.shared.binding(for: slot) == email)
        store.removeSlot(slot)
        #expect(AntigravityAccountRegistry.shared.binding(for: slot) == nil)
    }

    @Test func isolatedSlotReusesAMatchingRunningServerWithoutSpawning() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AgentNotchReuse-\(UUID())")
        let config = root.appendingPathComponent("config", isDirectory: true)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: config.path)
        defer { try? FileManager.default.removeItem(at: root) }

        let registry = AntigravityAccountRegistry()
        let slot = isolated(.antigravity)
        let account = Mutex("mine@example.invalid")
        var provider = AntigravityProvider(slot: slot, isolatedDirectory: root, discovery: processDiscovery(ports: [4100])) { _, method in
            guard method == .status else { throw UsageProviderError.unavailable("No grouped quota") }
            return Self.status(account.withLock { $0 })
        }
        provider.accountRegistry = registry

        // Nothing known yet for this slot in this session: no reuse.
        #expect(try await provider.readingFromRunningProcess(matching: "other@example.invalid") == nil)
        registry.register("Mine@example.invalid", for: slot)
        let reused = try await provider.fetch()
        #expect(reused.account == "mine@example.invalid")
        #expect(registry.binding(for: slot) == "mine@example.invalid")

        account.withLock { $0 = "someone-else@example.invalid" }
        #expect(try await provider.readingFromRunningProcess(matching: "mine@example.invalid") == nil)
    }

    @Test func startupRaceReconcilesDuplicatePrimaryAntigravityAndNeverRetainsIt() async throws {
        let suite = "local.agentnotch.antigravity-race.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let baseline = ProviderSnapshot(
            id: .antigravity, account: nil, plan: "Pro",
            windows: [LimitWindow(id: "gemini-session", label: "Gemini session", usedFraction: 0.25, span: .session)],
            fetchedAt: Date(timeIntervalSince1970: 1_799_990_000)
        )
        defaults.set(try JSONEncoder().encode(["antigravity": baseline]), forKey: UsageStore.savedReadingsKey)

        let registry = AntigravityAccountRegistry()
        let added = isolated(.antigravity)
        var primary = AntigravityProvider(discovery: processDiscovery(ports: [4100])) { _, method in
            guard method == .status else { throw UsageProviderError.unavailable("No grouped quota") }
            return Self.status("added@example.invalid", remaining: 0.1)
        }
        primary.accountRegistry = registry
        var isolatedProvider = AntigravityProvider(
            slot: added, isolatedDirectory: URL(fileURLWithPath: "/synthetic"),
            isolatedFetch: { _ in try AntigravityQuota.parse(Self.status("added@example.invalid", remaining: 0.1), grouped: false) }
        )
        isolatedProvider.accountRegistry = registry

        let store = UsageStore(
            providers: [primary, isolatedProvider],
            savedReadings: defaults,
            enabledSlots: [.primary(.antigravity), added],
            antigravityRegistry: registry
        )

        // Primary finishes first before the isolated slot has registered its email at launch.
        store.refresh(.primary(.antigravity))
        await settle(store)
        #expect(store.status(for: .primary(.antigravity)).snapshot?.account == "added@example.invalid")

        // Once the isolated slot completes and registers, primary rolls back to its own saved baseline
        // instead of freezing the added account's numbers onto the primary card.
        store.refresh(added)
        await settle(store)
        #expect(store.status(for: added).snapshot?.account == "added@example.invalid")
        #expect(store.status(for: .primary(.antigravity)).snapshot?.headline?.usedFraction == 0.25)
        #expect(store.status(for: .primary(.antigravity)).isStale)
        #expect(store.isAwaitingOwnerTool(.primary(.antigravity)))
        #expect(primary.preferredEndpoint == nil)

        // Without a pre-launch saved baseline, duplicate primary drops to needsAuth instead of keeping the added account.
        let freshRegistry = AntigravityAccountRegistry()
        var primaryNoBaseline = AntigravityProvider(discovery: processDiscovery(ports: [4100])) { _, method in
            guard method == .status else { throw UsageProviderError.unavailable("No grouped quota") }
            return Self.status("added@example.invalid", remaining: 0.1)
        }
        primaryNoBaseline.accountRegistry = freshRegistry
        var isolatedNoBaseline = AntigravityProvider(
            slot: added, isolatedDirectory: URL(fileURLWithPath: "/synthetic"),
            isolatedFetch: { _ in try AntigravityQuota.parse(Self.status("added@example.invalid", remaining: 0.1), grouped: false) }
        )
        isolatedNoBaseline.accountRegistry = freshRegistry
        let freshStore = UsageStore(
            providers: [primaryNoBaseline, isolatedNoBaseline],
            enabledSlots: [.primary(.antigravity), added],
            antigravityRegistry: freshRegistry
        )
        freshStore.refresh(.primary(.antigravity))
        await settle(freshStore)
        freshStore.refresh(added)
        await settle(freshStore)
        #expect(freshStore.status(for: .primary(.antigravity)) == .needsAuth(AntigravityProvider.openAntigravityMessage))
    }

    @Test func midFlightIsolatedCollisionPreservesValidPrimaryReadingAndClearsBaseline() async throws {
        let suite = "local.agentnotch.antigravity-preserve.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let baseline = ProviderSnapshot(
            id: .antigravity, account: nil, plan: "Pro",
            windows: [LimitWindow(id: "gemini-session", label: "Gemini session", usedFraction: 0.25, span: .session)],
            fetchedAt: Date(timeIntervalSince1970: 1_799_990_000)
        )
        defaults.set(try JSONEncoder().encode(["antigravity": baseline]), forKey: UsageStore.savedReadingsKey)

        let registry = AntigravityAccountRegistry()
        let added = isolated(.antigravity)
        let nextPrimary = Mutex<ProviderSnapshot>(
            try AntigravityQuota.parse(Self.status("primary@example.invalid", remaining: 0.4), grouped: false)
        )
        nonisolated struct StubProvider: UsageProvider {
            let slot: AccountSlotID
            var id: ProviderID { slot.vendor }
            let run: @Sendable () async throws -> ProviderSnapshot
            func fetch() async throws -> ProviderSnapshot { try await run() }
        }
        let primaryStub = StubProvider(slot: .primary(.antigravity)) { nextPrimary.withLock { $0 } }
        let addedStub = StubProvider(slot: added) {
            try AntigravityQuota.parse(Self.status("added@example.invalid", remaining: 0.1), grouped: false)
        }
        let store = UsageStore(
            providers: [primaryStub, addedStub],
            savedReadings: defaults,
            enabledSlots: [.primary(.antigravity), added],
            antigravityRegistry: registry
        )

        // Primary fetches a genuine non-duplicate live reading before isolated finishes (baseline stays until isolated registers).
        store.refresh(.primary(.antigravity))
        await settle(store)
        #expect(store.status(for: .primary(.antigravity)).snapshot?.headline?.usedFraction == 0.6)

        // Isolated finishes and registers; primary is NOT a duplicate, so baseline is cleared and live reading stays.
        store.refresh(added)
        await settle(store)
        #expect(store.status(for: .primary(.antigravity)).snapshot?.headline?.usedFraction == 0.6)
        #expect(store.status(for: .primary(.antigravity)).isStale == false)

        // If a later primary fetch returns the isolated account mid-flight, the valid 0.6 reading is kept stale
        // (never reverted to the 0.25 launch baseline or wiped to needsAuth).
        let duplicate = try AntigravityQuota.parse(Self.status("added@example.invalid", remaining: 0.1), grouped: false)
        nextPrimary.withLock { $0 = duplicate }
        store.refresh(.primary(.antigravity))
        await settle(store)
        #expect(store.status(for: .primary(.antigravity)).snapshot?.headline?.usedFraction == 0.6)
        #expect(store.status(for: .primary(.antigravity)).isStale)
        #expect(store.isAwaitingOwnerTool(.primary(.antigravity)))
    }

    // MARK: - Codex CLI renewal

    @Test func codexRenewalIsThrottledAndResetByAClick() async {
        let clock = Clock()
        let runs = Mutex(0)
        let renewal = CodexCLIRenewal(directory: nil, clock: { clock.now }, runCLI: { runs.withLock { $0 += 1 } })
        #expect(renewal.directory == nil)
        #expect(await renewal.renew())
        #expect(await renewal.renew() == false)
        clock.advance(CodexCLIRenewal.minInterval - 1)
        #expect(await renewal.renew() == false)
        clock.advance(2)
        #expect(await renewal.renew())
        renewal.resetBackoff()
        #expect(await renewal.renew())
        #expect(runs.withLock { $0 } == 3)

        let provider = CodexLocalProvider(renewal: renewal)
        #expect(await renewal.renew() == false)
        provider.resetManualBackoff()
        #expect(await renewal.renew())
    }

    @Test func primaryCodexGetsDefaultHomeRenewal() throws {
        #if !AGENTNOTCH_DEMO
        let provider = try #require(LiveUsageProviders.makeProvider(for: .primary(.codex)) as? CodexLocalProvider)
        let renewal = try #require(provider.renewal)
        #expect(renewal.directory == nil)
        #expect(provider.authFileURL == nil)
        #endif
        #expect(CodexLocalProvider.defaultAuthFile.path == NSHomeDirectory() + "/.codex/auth.json")
    }

    @Test func codexRenewalRunsOnlyWhenTheAuthFileExists() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AgentNotchCodex-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let auth = root.appendingPathComponent("auth.json")
        let runs = Mutex(0)
        let renewal = CodexCLIRenewal(directory: root, runCLI: { runs.withLock { $0 += 1 } })
        let provider = CodexLocalProvider(slot: isolated(.codex), authFileURL: auth, renewal: renewal)

        let signIn = "needsAuth:Sign in to ChatGPT in Settings to update your usage"
        #expect(await Self.failure { try await provider.fetch() } == signIn)
        #expect(runs.withLock { $0 } == 0)

        // Signed out: the file exists but holds no access token. The CLI is asked to renew once.
        try Data(#"{"tokens":{}}"#.utf8).write(to: auth)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: auth.path)
        for _ in 0..<3 {
            #expect(await Self.failure { try await provider.fetch() } == signIn)
        }
        #expect(runs.withLock { $0 } == 1)
    }
}
