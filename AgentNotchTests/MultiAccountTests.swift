import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import Testing
@testable import AgentNotch

@MainActor
struct MultiAccountTests {
    private static let instance = "01234567-89ab-cdef-0123-456789abcdef"

    private func isolated(_ vendor: ProviderID) -> AccountSlotID {
        AccountSlotID(rawValue: "\(vendor.rawValue):\(UUID().uuidString.lowercased())")!
    }

    private func temporaryDefaults() throws -> (UserDefaults, String) {
        let suite = "local.agentnotch.multi.\(UUID())"
        return (try #require(UserDefaults(suiteName: suite)), suite)
    }

    private func temporaryPaths() -> (URL, AccountPaths) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AgentNotchMulti-\(UUID())")
        return (root, AccountPaths(baseDirectory: root.appendingPathComponent("accounts", isDirectory: true)))
    }

    @Test func antigravityEnvironmentForcesFileTokenStorage() {
        let dir = URL(fileURLWithPath: "/tmp/agentnotch-antigravity-test", isDirectory: true)
        let env = VendorAccountLoginRunner.antigravityEnvironment(dir)
        #expect(env["HOME"] == dir.path)
        #expect(env["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] == "1")
        #expect(env["AGY_ACP_FORCE_FILE_STORAGE"] == "1")
        #expect(env["AGY_CLI_DISABLE_AUTO_UPDATE"] == "1")
    }

    @Test func slotIDsAreCanonicalAndKeepLegacyKeys() throws {
        for vendor in ProviderID.allCases {
            let primary = try #require(AccountSlotID(rawValue: vendor.rawValue))
            let added = try #require(AccountSlotID(rawValue: "\(vendor.rawValue):\(Self.instance)"))
            #expect(primary == .primary(vendor))
            #expect(primary.isPrimary)
            #expect(added.vendor == vendor && !added.isPrimary && added.instanceID == Self.instance)
            for slot in [primary, added] {
                let data = try JSONEncoder().encode(slot)
                #expect(try JSONDecoder().decode(AccountSlotID.self, from: data) == slot)
            }
        }
        let invalid = ["claude:", "claude:../\(Self.instance)", "claude:\(Self.instance.uppercased())",
                       "codex:\(Self.instance):", "cursor", "grok", "claude:\(Self.instance.dropLast())",
                       "claude:\(Self.instance)/", "claude:\(Self.instance) ", "retired:\(Self.instance)"]
        for raw in invalid { #expect(AccountSlotID(rawValue: raw) == nil) }
    }

    @Test func preferencesPersistAccountOrderAndSyncLegacyAccess() throws {
        let (defaults, suite) = try temporaryDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["claude", "antigravity"], forKey: "usageAccessProviders")
        let preferences = Preferences(defaults: defaults, loginItemEnabled: false)
        let grok = try #require(preferences.addConnectedAccount(vendor: .grokBuild)?.slot)
        let claude = try #require(preferences.addConnectedAccount(vendor: .claude)?.slot)
        let laterClaude = try #require(preferences.addConnectedAccount(vendor: .claude, enabled: false)?.slot)
        preferences.usageAccessProviders = [.claude, .codex]
        #expect(preferences.enabledAccountSlots == [grok, claude, .primary(.claude), .primary(.codex)])
        preferences.setAccountAccess(.primary(.antigravity), allowed: true)
        #expect(preferences.usageAccessProviders == [.claude, .codex, .antigravity])
        preferences.setAccountAccess(laterClaude, allowed: true)
        preferences.setAccountAccess(isolated(.codex), allowed: true)
        #expect(preferences.enabledAccountSlots.count == 6)
        #expect(preferences.displayTitle(for: laterClaude) == "Claude 3")
        #expect(preferences.displayTitle(for: claude, liveAccount: " sample@example.test ") == "sample@example.test")

        let clean = try #require(defaults.data(forKey: "connectedAccounts.v1"))
        var records = try #require(JSONSerialization.jsonObject(with: clean) as? [[String: Any]])
        records.insert(["slot": "claude:../escape", "createdAt": 0], at: 1)
        records.append(["slot": "codex", "createdAt": 0])
        records.append(records[0])
        defaults.set(try JSONSerialization.data(withJSONObject: records), forKey: "connectedAccounts.v1")
        let reopened = Preferences(defaults: defaults, loginItemEnabled: false)
        #expect(reopened.connectedAccounts.map(\.slot) == [grok, claude, laterClaude])
        #if !AGENTNOTCH_DEMO
        #expect(reopened.visibleAccountSlots == [.primary(.claude), claude, laterClaude, .primary(.codex), grok, .primary(.antigravity)])
        #endif
        reopened.removeConnectedAccount(.primary(.claude))
        reopened.removeConnectedAccount(claude)
        #expect(reopened.connectedAccounts(for: .claude).map(\.slot) == [laterClaude])
        #expect(!reopened.enabledAccountSlots.contains(claude))
        #expect(reopened.usageAccessProviders.contains(.claude))
        #expect(reopened.displayTitle(for: laterClaude) == "Claude 2")
    }

    @Test func accountPathsRejectLinksAndKeepDirectoriesPrivate() throws {
        let (root, paths) = temporaryPaths()
        defer { try? FileManager.default.removeItem(at: root) }
        let slot = isolated(.codex)
        let directory = try paths.directory(for: slot)
        for url in [paths.baseDirectory, directory.deletingLastPathComponent(), directory] {
            var info = stat()
            #expect(lstat(url.path, &info) == 0)
            #expect(info.st_mode & 0o777 == 0o700)
            #expect(info.st_uid == getuid())
        }
        paths.removeDirectory(for: .primary(.codex))
        #expect(FileManager.default.fileExists(atPath: directory.path))
        paths.removeDirectory(for: slot)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        let target = root.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        for link in [directory, directory.deletingLastPathComponent(), paths.baseDirectory] {
            if FileManager.default.fileExists(atPath: link.path) {
                try FileManager.default.removeItem(at: link)
            }
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
            #expect(throws: UsageProviderError.self) { try paths.directory(for: slot) }
            paths.removeDirectory(for: slot)
            #expect(FileManager.default.fileExists(atPath: target.path))
        }
    }

    @Test func claudeIsolatedServiceUsesNFCAndExactRegistration() throws {
        let nfc = "/tmp/café"
        let config = URL(fileURLWithPath: nfc.decomposedStringWithCanonicalMapping + "/", isDirectory: true)
        let expected = SHA256.hash(data: Data(nfc.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
        let service = ClaudeOAuthStore.keychainService(forConfigDirectory: config)
        let slot = isolated(.claude)
        let now = Date()
        let raw = Data(#"{"claudeAiOauth":{"accessToken":"mock","refreshToken":"drop-me","expiresAt":4102444800}}"#.utf8)
        #expect(service == "Claude Code-credentials-" + expected)
        #expect(ClaudeOAuthStore.keychainService(forConfigDirectory: nil) == "Claude Code-credentials")
        #expect(!Keychain.readableServices.contains(service))
        #expect(throws: UsageProviderError.self) { try KeychainCredentialSanitizer.sanitize(service: service, raw: raw, now: now) }
        #expect(Keychain.registerIsolatedClaudeService(service, for: slot))
        defer { Keychain.unregisterIsolatedClaudeService(for: slot) }
        #expect(!Keychain.registerIsolatedClaudeService(service, for: isolated(.claude)))
        #expect(!Keychain.registerIsolatedClaudeService(service.uppercased(), for: slot))
        #expect(Keychain.slot(for: service) == slot && Keychain.readableServices.contains(service))

        let reader = KeychainAccessReader(
            isSlotApproved: { $0 == slot }, isSlotRefused: { _ in false }, setSlotRefused: { _, _ in },
            directRead: { _, _, _, _ in .data(raw) }, resolveAccount: { _ in .unavailable },
            isKeychainUnlocked: { false }, toolRead: { _, _ in nil }
        )
        let approved = try reader.data(service: service, account: nil, dataProtection: false)
        let sanitized = try #require(approved)
        #expect(ClaudeOAuthSession.fromClaudeCodeBlob(sanitized)?.accessToken == "mock")
        #expect(!String(decoding: sanitized, as: UTF8.self).contains("drop-me"))
        Keychain.unregisterIsolatedClaudeService(for: slot)
        #expect(try reader.data(service: service, account: nil, dataProtection: false) == nil)
        #expect(Keychain.slot(for: "Claude Code-credentials") == .primary(.claude))
    }

    @Test func pollingCooldownEventsAndSavedReadingsAreIndependent() async throws {
        let (defaults, suite) = try temporaryDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = AccountSlotID.primary(.claude)
        let second = isolated(.claude)
        let third = AccountSlotID.primary(.antigravity)
        let fourth = isolated(.antigravity)
        let slots = [first, second, third, fourth]
        let fixtures = slots.map { FixtureProvider(slot: $0, readings: ReadingQueue()) }
        let store = UsageStore(providers: fixtures, savedReadings: defaults, enabledSlots: Set(slots))
        for (index, fixture) in fixtures.enumerated() {
            await fixture.readings.append(.success(snapshot(fixture.slot, usage: Double(index + 1) / 10)))
        }
        store.refreshAll()
        for slot in slots { await store.refreshTask(for: slot)?.value }
        #expect(slots.compactMap { store.status(for: $0).snapshot?.headline?.usedFraction } == [0.1, 0.2, 0.3, 0.4])
        #expect(Set(store.statuses.keys) == [.claude, .antigravity])

        await fixtures[0].readings.append(.failure(.rateLimited(retryAfter: 120)))
        await fixtures[1].readings.append(.success(snapshot(second, usage: 1)))
        store.refresh(first)
        store.refresh(second)
        for slot in [first, second] { await store.refreshTask(for: slot)?.value }
        #expect(store.latestLimitEvents == [LimitEvent(slot: second, windowID: "quota", kind: .exhausted)])
        store.refresh(first, manual: true)
        #expect(store.refreshTask(for: first) == nil)
        await fixtures[3].readings.append(.success(snapshot(fourth, usage: 0.5)))
        store.refresh(fourth)
        await store.refreshTask(for: fourth)?.value
        #expect(store.status(for: fourth).snapshot?.headline?.usedFraction == 0.5)

        let restored = UsageStore(providers: fixtures, savedReadings: defaults, enabledSlots: Set(slots))
        for slot in slots {
            let snapshot = try #require(restored.status(for: slot).snapshot)
            #expect(snapshot.account == nil && snapshot.accountBinding == nil && snapshot.sessions.isEmpty)
        }
        store.removeSlot(second)
        #expect(store.status(for: second) == .waiting)
        #expect(store.latestLimitEvents.isEmpty)
        let data = try #require(defaults.data(forKey: UsageStore.savedReadingsKey))
        let saved = try JSONDecoder().decode([String: ProviderSnapshot].self, from: data)
        #expect(Set(saved.keys) == [first.rawValue, third.rawValue, fourth.rawValue])
    }

    @Test(arguments: ProviderID.allCases)
    func coordinatorAddsCancelsReconnectsAndRemoves(vendor: ProviderID) async throws {
        let (defaults, suite) = try temporaryDefaults()
        let (root, paths) = temporaryPaths()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let preferences = Preferences(defaults: defaults, loginItemEnabled: false)
        let runner = MockLogin(paths: paths)
        let store = UsageStore(providers: [], savedReadings: defaults, enabledSlots: [])
        let coordinator = AccountLoginCoordinator(makeProvider: { slot, _ in
            FixtureProvider(slot: slot, readings: ReadingQueue())
        })

        await runner.setBehavior(.wait)
        let cancelled = try #require(coordinator.add(vendor, preferences: preferences, store: store, runner: runner, paths: paths))
        let cancelledSlot = try #require(coordinator.activeSlot(for: vendor))
        await runner.waitForStart()
        #expect(coordinator.add(vendor, preferences: preferences, store: store, runner: runner, paths: paths) == nil)
        coordinator.cancel(vendor)
        await cancelled.value
        #expect(await runner.removals == [cancelledSlot])
        #expect(coordinator.errors[vendor] == nil)
        #expect(preferences.connectedAccounts.isEmpty)
        #expect(throws: UsageProviderError.self) { try paths.directory(for: cancelledSlot, create: false) }

        await runner.setBehavior(.fail)
        let failing = try #require(coordinator.add(vendor, preferences: preferences, store: store, runner: runner, paths: paths))
        let failedSlot = try #require(coordinator.activeSlot(for: vendor))
        await failing.value
        #expect(coordinator.errors[vendor] == "Mock login failed")
        #expect(preferences.connectedAccounts.isEmpty)
        #expect(throws: UsageProviderError.self) { try paths.directory(for: failedSlot, create: false) }

        await runner.setBehavior(.succeed)
        let add = try #require(coordinator.add(vendor, preferences: preferences, store: store, runner: runner, paths: paths))
        await add.value
        let connected = try #require(preferences.connectedAccounts(for: vendor).only)
        #expect(preferences.enabledAccountSlots.contains(connected.slot))
        let reconnect = try #require(coordinator.reconnect(connected.slot, preferences: preferences, store: store, runner: runner, paths: paths))
        await reconnect.value
        #expect(preferences.connectedAccounts == [connected])
        #expect(await runner.signIns.suffix(2) == [connected.slot, connected.slot])
        let remove = try #require(coordinator.remove(connected.slot, preferences: preferences, store: store, runner: runner))
        await remove.value
        #expect(preferences.connectedAccounts.isEmpty)
        #expect(store.status(for: connected.slot) == .waiting)
        #expect(throws: UsageProviderError.self) { try paths.directory(for: connected.slot, create: false) }
    }

    @Test func codexConfigForcesFileStorageAndRefusesSymlinks() throws {
        let (root, paths) = temporaryPaths()
        defer { try? FileManager.default.removeItem(at: root) }
        let slot = isolated(.codex)
        let directory = try paths.directory(for: slot)
        let config = directory.appendingPathComponent("config.toml")
        try VendorAccountLoginRunner.configureCodex(directory)
        var info = stat()
        #expect(lstat(config.path, &info) == 0 && info.st_mode & 0o777 == 0o600)
        try Data("cli_auth_credentials_store = \"keyring\"\n[features]\nother = true\n".utf8).write(to: config)
        try VendorAccountLoginRunner.configureCodex(directory)
        #expect(try String(contentsOf: config, encoding: .utf8) ==
            "cli_auth_credentials_store = \"file\"\n[features]\nother = true\n")
        let fixture = root.appendingPathComponent("fixture.toml")
        try Data("fixture".utf8).write(to: fixture)
        try FileManager.default.removeItem(at: config)
        try FileManager.default.createSymbolicLink(at: config, withDestinationURL: fixture)
        #expect(throws: UsageProviderError.self) { try VendorAccountLoginRunner.configureCodex(directory) }
        #expect(try String(contentsOf: fixture, encoding: .utf8) == "fixture")
    }

    @Test func cliExchangeReadsOnlyMatchingACPReplies() async throws {
        let (root, paths) = temporaryPaths()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = try paths.directory(for: isolated(.antigravity))
        let command = #"""
            read -r initialize
            case "$initialize" in *'"method":"initialize"'*) ;; *) exit 1 ;; esac
            printf '%s\n' 'status line' '{"id":7,"result":{}}' '{"id":1,"result":{}}'
            read -r authenticate
            case "$authenticate" in *'"methodId":"oauth-personal"'*) ;; *) exit 1 ;; esac
            printf '%s' '{"id":2,'
            printf '%s\n' '"result":{"authenticated":true}}'
            """#
        let authenticated = try await AccountCLI.withProcess(
            URL(fileURLWithPath: "/bin/sh"), ["-c", command], in: directory, env: [:], timeout: .seconds(3),
            interactive: true
        ) { child in
            try await child.initialize()
            let reply = try await child.request(id: 2, method: "authenticate", params: ["methodId": "oauth-personal"])
            return (reply["result"] as? [String: Bool])?["authenticated"]
        }
        #expect(authenticated == true)
    }

    @Test func cancellingCLIReapsChildThatIgnoresTermination() async throws {
        let (root, paths) = temporaryPaths()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = try paths.directory(for: isolated(.antigravity))
        let pidFile = directory.appendingPathComponent("pid")
        let command = #"trap '' TERM; printf '%s' "$$" > pid; while :; do :; done"#
        let task = Task {
            try await AccountCLI.run(URL(fileURLWithPath: "/bin/sh"), ["-c", command], in: directory, env: [:], timeout: .seconds(3))
        }
        defer { task.cancel() }
        var pid: Int32?
        let deadline = ContinuousClock.now + .seconds(2)
        while pid == nil, ContinuousClock.now < deadline {
            pid = (try? String(contentsOf: pidFile, encoding: .utf8)).flatMap(Int32.init)
            if pid == nil { try await Task.sleep(for: .milliseconds(10)) }
        }
        let child = try #require(pid)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(kill(child, 0) == -1 && errno == ESRCH)
    }

    @Test func antigravityUsesIsolatedFetchAndExcludesOwnedIsolatedProcessesFromPrimary() async throws {
        let directory = URL(fileURLWithPath: "/sample home/accounts/antigravity/\(Self.instance)", isDirectory: true)
        let slot = isolated(.antigravity)
        let answer = snapshot(slot, usage: 0.3)
        let provider = AntigravityProvider(slot: slot, isolatedDirectory: directory, isolatedFetch: { url in
            #expect(url == directory)
            return answer
        })
        #expect(try await provider.fetch() == answer)

        let config = directory.appendingPathComponent("config", isDirectory: true)
        let executable = URL(fileURLWithPath: "/fixture/agy")
        var discovery = AntigravityDiscovery()
        discovery.isolatedBaseDirectory = URL(fileURLWithPath: "/sample home/accounts", isDirectory: true)
        discovery.signedExecutables = [executable]
        discovery.isExecutable = { _ in true }
        discovery.verifySignedProcess = { _, _ in true }
        discovery.alive = { _ in true }
        discovery.run = { command, args in
            if command == "/usr/sbin/lsof" {
                return args.contains("12") ? "n127.0.0.1:2345\nn*:5000" : "n127.0.0.1:3456"
            }
            if args.contains("12") {
                return "12 \(getuid()) \(executable.path) acp --gemini_dir=\(config.path) --app-data-dir antigravity-acp"
            }
            if args.contains("13") { return "13 \(getuid()) \(executable.path) acp" }
            return "12 \(executable.path)\n13 \(executable.path)"
        }
        #expect(discovery.processEndpoints()?.map(\.port) == [3456])
        #expect(discovery.isolatedEndpoints(config: config).map(\.port) == [2345])
    }

    @Test func notchLayoutsFitAndRouteToTheSecondAccount() async throws {
        for edge in NotchEdge.allCases {
            for count in 0...8 {
                let layout = NotchLayout(edge: edge, cells: count, isExpanded: true, tooltipHeight: 380)
                let panel = CGRect(origin: .zero, size: layout.panelSize)
                for screen in [CGSize(width: 1280, height: 800), CGSize(width: 1440, height: 900)] {
                    #expect(CGRect(origin: .zero, size: screen).contains(panel))
                }
                for index in 0..<count {
                    let cell = layout.cellRect(index)
                    #expect(panel.contains(cell))
                    #expect(panel.contains(layout.tooltipRect(for: index)))
                    #expect(!cell.intersects(layout.tooltipRect(for: index)))
                    if index > 0 {
                        let previous = layout.cellRect(index - 1)
                        #expect(layout.isStacked ? previous.maxY <= cell.minY : previous.maxX <= cell.minX)
                    }
                }
                if (2...4).contains(count) {
                    let distance = layout.main(of: layout.ringCenter(1)) - layout.main(of: layout.ringCenter(0))
                    #expect(distance == (layout.isStacked ? 102 : 84))
                }
            }
        }

        let (defaults, suite) = try temporaryDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults, loginItemEnabled: false)
        preferences.notchVisibility = .alwaysShow
        preferences.usageAccessProviders = [.claude]
        let second = try #require(preferences.addConnectedAccount(vendor: .claude)?.slot)
        let readings = ReadingQueue()
        let store = UsageStore(providers: [
            FixtureProvider(slot: .primary(.claude), readings: ReadingQueue()),
            FixtureProvider(slot: second, readings: readings),
        ])
        let model = NotchViewModel(preferences: preferences, store: store)
        let index = try #require(model.slots.firstIndex(of: second))
        model.pointerMoved(to: model.layout.ringCenter(index))
        #expect(model.hoveredSlot == second)
        await readings.append(.success(snapshot(second, usage: 0.7)))
        model.cellClicked(second)
        await store.refreshTask(for: second)?.value
        #expect(model.spinTurnsBySlot == [second: 1])
        #expect(model.spinTurns.isEmpty)
        #expect(model.status(for: second).snapshot?.headline?.usedFraction == 0.7)
        model.pointerMoved(to: model.layout.ringCenter(0))
        model.handleLimitEvents([LimitEvent(slot: second, windowID: "quota", kind: .exhausted)])
        #expect(model.hoveredSlot == second && model.hoveredIndex == index)
    }

    @Test func antigravityDiscoveryPrefersMostRecentlyModifiedVersionDirectory() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentNotchAgyOrder-\(UUID())", isDirectory: true)
            .resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: home) }
        let versions = home.appendingPathComponent(".t3/tools/antigravity-acp/darwin-arm64/versions", isDirectory: true)
        let olderDir = versions.appendingPathComponent("ffff0000", isDirectory: true)
        let newerDir = versions.appendingPathComponent("00001111", isDirectory: true)
        try FileManager.default.createDirectory(at: olderDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: newerDir, withIntermediateDirectories: true)
        let olderExe = olderDir.appendingPathComponent("antigravity")
        let newerExe = newerDir.appendingPathComponent("antigravity")
        for exe in [olderExe, newerExe] {
            try Data("#!/bin/sh\n".utf8).write(to: exe)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
        }
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: olderDir.path)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_800_000_000)], ofItemAtPath: newerDir.path)

        let discovered = AntigravityDiscovery.discoverSignedExecutables(home: home)
            .filter { $0.path.hasPrefix(home.standardizedFileURL.path + "/") }
        #expect(discovered == [newerExe.standardizedFileURL, olderExe.standardizedFileURL])
    }

    @Test func isolatedCodexAndGrokProvidersReportSettingsAuthHintWhenMissing() async {
        let (root, paths) = temporaryPaths()
        defer { try? FileManager.default.removeItem(at: root) }
        let codexDir = (try? paths.location(for: isolated(.codex))) ?? root.appendingPathComponent("codex")
        let grokSlot = isolated(.grokBuild)
        let grokDir = (try? paths.location(for: grokSlot)) ?? root.appendingPathComponent("grok")

        let codex = CodexLocalProvider(
            slot: isolated(.codex),
            authFileURL: codexDir.appendingPathComponent("auth.json"),
            renewal: CodexCLIRenewal(directory: codexDir)
        )
        do {
            _ = try await codex.fetch()
            Issue.record("expected missing isolated Codex auth to require sign-in")
        } catch let error as UsageProviderError {
            #expect(error.message == "Sign in to ChatGPT in Settings to update your usage")
        } catch {
            Issue.record("unexpected Codex error: \(error)")
        }

        let grok = GrokBuildProvider(
            authURL: grokDir.appendingPathComponent("auth.json"),
            renewal: GrokCLIRenewal(grokHome: grokDir),
            slot: grokSlot
        )
        do {
            _ = try await grok.fetch()
            Issue.record("expected missing isolated Grok auth to require sign-in")
        } catch let error as UsageProviderError {
            #expect(error.message == "Sign in to Grok in Settings to update your usage")
        } catch {
            Issue.record("unexpected Grok error: \(error)")
        }
    }

    @Test func antigravityPruneEphemeralArtifactsRemovesJunkPreservesAuthAndSkipsSymlinks() throws {
        let (root, paths) = temporaryPaths()
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = try paths.directory(for: isolated(.antigravity))
        let acp = dir.appendingPathComponent("config/antigravity-acp", isDirectory: true)
        for sub in ["conversations", "brain/session-1", "implicit", "log", "cache"] {
            try FileManager.default.createDirectory(at: acp.appendingPathComponent(sub, isDirectory: true), withIntermediateDirectories: true)
        }
        let ephemeralFiles = [
            acp.appendingPathComponent("conversations/session.db"),
            acp.appendingPathComponent("brain/session-1/notes.txt"),
            acp.appendingPathComponent("implicit/state.pb"),
            acp.appendingPathComponent("log/acp.log"),
        ]
        let preservedFiles = [
            acp.appendingPathComponent("antigravity-oauth-token"),
            acp.appendingPathComponent("jetski_state.pbtxt"),
            acp.appendingPathComponent("cache/acp-auth-state.json"),
            acp.appendingPathComponent("installation_id"),
        ]
        for file in ephemeralFiles + preservedFiles {
            try Data("fixture".utf8).write(to: file)
        }
        let externalTarget = root.appendingPathComponent("keep-me.txt")
        try Data("precious".utf8).write(to: externalTarget)
        let symlinkEntry = acp.appendingPathComponent("log/link-to-external.log")
        try FileManager.default.createSymbolicLink(at: symlinkEntry, withDestinationURL: externalTarget)

        AntigravityProvider.pruneEphemeralArtifacts(in: dir)

        for file in ephemeralFiles {
            #expect(!FileManager.default.fileExists(atPath: file.path))
        }
        #expect(!FileManager.default.fileExists(atPath: acp.appendingPathComponent("brain/session-1").path))
        for file in preservedFiles {
            #expect(FileManager.default.fileExists(atPath: file.path))
        }
        #expect(FileManager.default.fileExists(atPath: externalTarget.path))
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: symlinkEntry.path)) == externalTarget.path)
    }

    @Test func antigravityCLIArgumentsDisableTelemetryAndLogging() {
        let config = URL(fileURLWithPath: "/tmp/example/config", isDirectory: true)
        let args = VendorAccountLoginRunner.antigravityArguments(config)
        #expect(args.contains("--disable-telemetry"))
        #expect(args.contains("--cli_log_file"))
        if let flag = args.firstIndex(of: "--cli_log_file") {
            #expect(flag + 1 < args.count && args[flag + 1] == "/dev/null")
        } else {
            Issue.record("missing --cli_log_file flag")
        }
    }

    @Test func notchViewModelAssignsVendorBadgesOnlyWhenMultipleAccountsVisible() throws {
        let (defaults, suite) = try temporaryDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults, loginItemEnabled: false)
        preferences.usageAccessProviders = [.antigravity, .claude]
        let model = NotchViewModel(preferences: preferences, store: UsageStore(providers: []))

        #expect(model.vendorBadgeIndex(for: .primary(.antigravity)) == nil)
        #expect(model.vendorBadgeIndex(for: .primary(.claude)) == nil)

        let second = try #require(preferences.addConnectedAccount(vendor: .antigravity)?.slot)
        #expect(model.vendorBadgeIndex(for: .primary(.antigravity)) == 1)
        #expect(model.vendorBadgeIndex(for: second) == 2)
        #expect(model.vendorBadgeIndex(for: .primary(.claude)) == nil)
    }

    @Test func accountRowAddedReadyStatusReadsConnectedWithoutOwnerTool() {
        let noPlan = ProviderSnapshot(
            id: .claude,
            account: "added@example.test",
            plan: nil,
            windows: [LimitWindow(id: "session", label: "Session", usedFraction: 0.2)],
            fetchedAt: .now
        )
        let addedLabel = AccountRow.statusLabel(
            id: .claude,
            status: .ready(noPlan, stale: false),
            isEnabled: true,
            grantsUsageAccess: true,
            isApproving: false,
            isAddedAccount: true
        )
        #expect(addedLabel == "Connected")

        let primaryLabel = AccountRow.statusLabel(
            id: .claude,
            status: .ready(noPlan, stale: false),
            isEnabled: true,
            grantsUsageAccess: true,
            isApproving: false,
            isAddedAccount: false
        )
        #expect(primaryLabel == "added@example.test")
    }

    @Test func cliCaptureReadsStdoutHandlesLargeStderrAndCapsOversizedStdout() async throws {
        let (root, paths) = temporaryPaths()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = try paths.directory(for: isolated(.grokBuild))
        let sh = URL(fileURLWithPath: "/bin/sh")

        let normal = try await AccountCLI.capture(
            sh,
            ["-c", "printf 'hello-stdout'; printf 'warn-stderr' >&2; exit 7"],
            in: directory,
            env: [:],
            timeout: .seconds(5)
        )
        #expect(normal.status == 7)
        #expect(String(decoding: normal.stdout, as: UTF8.self) == "hello-stdout")
        #expect(String(decoding: normal.stderr, as: UTF8.self) == "warn-stderr")

        // >128 KiB on stderr must not deadlock the child and must respect maxStderrBytes.
        let largeStderr = try await AccountCLI.capture(
            sh,
            ["-c", "head -c 204800 /dev/zero | tr '\\0' 'e' >&2; printf '{\"status\":\"ok\"}'"],
            in: directory,
            env: [:],
            timeout: .seconds(10),
            maxStdoutBytes: 1024,
            maxStderrBytes: 1024
        )
        #expect(largeStderr.status == 0)
        #expect(String(decoding: largeStderr.stdout, as: UTF8.self) == #"{"status":"ok"}"#)
        #expect(largeStderr.stderr.count == 1024)

        do {
            _ = try await AccountCLI.capture(
                sh,
                ["-c", "head -c 128 /dev/zero | tr '\\0' 'x'"],
                in: directory,
                env: [:],
                timeout: .seconds(5),
                maxStdoutBytes: 32
            )
            Issue.record("expected oversized stdout failure")
        } catch UsageProviderError.badResponse(let message) {
            #expect(message == "The local CLI reply was too large.")
        }
    }

    private func snapshot(_ slot: AccountSlotID, usage: Double) -> ProviderSnapshot {
        ProviderSnapshot(
            id: slot.vendor, account: "fixture@example.test", plan: "Pro",
            windows: [LimitWindow(id: "quota", label: "Quota", usedFraction: usage)],
            sessions: [AgentSession(id: "fixture", name: "Fixture", detail: "", activity: .idle, startedAt: .now)],
            fetchedAt: .now, accountBinding: slot.rawValue
        )
    }

    nonisolated private struct FixtureProvider: UsageProvider {
        let slot: AccountSlotID
        let readings: ReadingQueue
        var id: ProviderID { slot.vendor }
        func fetch() async throws -> ProviderSnapshot { try await readings.next() }
    }

    private actor ReadingQueue {
        var queue: [Result<ProviderSnapshot, UsageProviderError>] = []
        func append(_ reading: Result<ProviderSnapshot, UsageProviderError>) { queue.append(reading) }
        func next() throws -> ProviderSnapshot {
            guard !queue.isEmpty else { throw UsageProviderError.needsAuth("Fixture signed out") }
            return try queue.removeFirst().get()
        }
    }

    private actor MockLogin: AccountLoginPerforming {
        enum Behavior { case succeed, fail, wait }
        let paths: AccountPaths
        var behavior: Behavior = .succeed
        var signIns: [AccountSlotID] = []
        var removals: [AccountSlotID] = []
        private var started = false
        private var startWaiter: CheckedContinuation<Void, Never>?

        init(paths: AccountPaths) { self.paths = paths }
        func setBehavior(_ behavior: Behavior) { self.behavior = behavior }
        func waitForStart() async {
            if started { return }
            await withCheckedContinuation { startWaiter = $0 }
        }

        func signIn(slot: AccountSlotID) async throws {
            signIns.append(slot)
            _ = try paths.directory(for: slot)
            started = true
            startWaiter?.resume()
            startWaiter = nil
            switch behavior {
            case .succeed: break
            case .fail: throw UsageProviderError.needsAuth("Mock login failed")
            case .wait: try await Task.sleep(for: .seconds(30))
            }
        }

        func remove(slot: AccountSlotID) async {
            removals.append(slot)
            paths.removeDirectory(for: slot)
        }
    }
}

private extension Collection {
    var only: Element? { count == 1 ? first : nil }
}
