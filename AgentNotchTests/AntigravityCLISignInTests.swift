import Darwin
import Foundation
import AppKit
import SwiftUI
import Testing
@testable import AgentNotch

@MainActor struct AntigravityCLISignInTests {
    static let quota = #"{"status":"SUCCESS","num_turns":0,"command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-weekly","name":"Gemini weekly","window":"weekly","remaining_fraction":0,"reset_time":"2026-12-15T00:00:00Z"},{"id":"gemini-session","name":"Gemini session","window":"5h","remaining_fraction":0.4}]}]}}}"#

    private func fixture() throws -> URL {
        let parent = try #require(ProcessInfo.processInfo.environment["AGENTNOTCH_TEST_SCRATCH"])
        let root = URL(fileURLWithPath: parent).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
    private func script(_ text: String, in root: URL) throws -> URL {
        let url = root.appendingPathComponent("fake-cli")
        try Data(("#!/bin/sh\n" + text + "\n").utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }
    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Expected the controlled CLI operation to finish")
    }

    @Test func onlyGoogleAuthorizationURLsAreShown() {
        let valid = "https://accounts.google.com/o/oauth2/v2/auth?state=synthetic"
        #expect(AntigravityCLI.loginURL(in: "Open:\n\(valid)\nPaste code:")?.absoluteString == valid)
        for url in ["http://accounts.google.com/o/oauth2/auth", "https://accounts.google.com.evil.test/o/oauth2/auth",
                    "https://evil.test@accounts.google.com/o/oauth2/auth", "https://accounts.google.com:443/o/oauth2/auth",
                    "https://accounts.google.com/o/oauth2/auth#fragment", "https://accounts.google.com/other"] {
            #expect(AntigravityCLI.loginURL(in: url) == nil)
        }
    }

    @Test func childEnvironmentDoesNotInheritAnotherAccountOrAPIKeys() {
        let original = ProcessInfo.processInfo.environment["HOME"]
        let env = AntigravityCLI.environment(home: URL(fileURLWithPath: "/synthetic/profile"))
        #expect(env["HOME"] == "/synthetic/profile")
        #expect(env["GEMINI_HOME"] == "/synthetic/profile/.gemini")
        #expect(env["GOOGLE_API_KEY"] == nil)
        #expect(env["GEMINI_API_KEY"] == nil)
        #expect(env["GOOGLE_APPLICATION_CREDENTIALS"] == nil)
        #expect(ProcessInfo.processInfo.environment["HOME"] == original)
        #expect(!AntigravityCLI.trustedExecutable(URL(fileURLWithPath: "/bin/sh")))
    }

    @Test func exhaustedQuotaIsAValidFreshReadingForItsOwnConnection() throws {
        let a = AntigravityCLIProfile(id: UUID(), name: "Personal")
        let b = AntigravityCLIProfile(id: UUID(), name: "Work")
        let reading = try AntigravityCLI.parseUsage(Data(Self.quota.utf8), profile: a)
        #expect(reading.account == "Personal")
        #expect(reading.accountBinding == a.key)
        #expect(reading.ring.weekly?.usedFraction == 1)
        #expect(reading.ring.session?.usedFraction == 0.6)
        #expect(!reading.sourceIsStale)
        let accounts = AntigravityAccounts()
        accounts.register(a); accounts.register(b)
        _ = accounts.accept(reading)
        #expect(accounts.status(for: a.key).snapshot?.accountBinding == a.key)
        #expect(accounts.status(for: b.key).snapshot == nil)
        accounts.remove(a.key)
        _ = accounts.accept(reading)
        accounts.readdRemoved()
        #expect(!accounts.contains(a.key))
        #expect(accounts.contains(b.key))
    }

    @Test func promptsFailuresAndInvalidQuotaCannotBecomeUsage() {
        let profile = AntigravityCLIProfile(id: UUID(), name: "Work")
        for value in [Self.quota.replacingOccurrences(of: "SUCCESS", with: "ERROR"),
                      Self.quota.replacingOccurrences(of: "\"num_turns\":0", with: "\"num_turns\":1"),
                      Self.quota.replacingOccurrences(of: "\"name\":\"usage\"", with: "\"name\":\"prompt\""),
                      Self.quota.replacingOccurrences(of: "\"remaining_fraction\":0,", with: "\"remaining_fraction\":2,")
                          .replacingOccurrences(of: "\"remaining_fraction\":0.4", with: "\"remaining_fraction\":-1") ] {
            #expect(throws: (any Error).self) { try AntigravityCLI.parseUsage(Data(value.utf8), profile: profile) }
        }
    }

    @Test func invalidProfileMetadataFailsClosed() throws {
        let name = "cli-profiles-\(UUID())", defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let profile = AntigravityCLIProfile(id: UUID(), name: "Work")
        defaults.set(try JSONEncoder().encode([profile]), forKey: AntigravityCLI.profilesKey)
        #expect(AntigravityCLI.profiles(defaults: defaults) == [profile])
        defaults.set(try JSONEncoder().encode([profile, profile]), forKey: AntigravityCLI.profilesKey)
        #expect(AntigravityCLI.profiles(defaults: defaults).isEmpty)
        defaults.set(Data(repeating: 0, count: 16_385), forKey: AntigravityCLI.profilesKey)
        #expect(AntigravityCLI.profiles(defaults: defaults).isEmpty)
        #expect(AntigravityCLI.profileID("profile:../elsewhere") == nil)
    }

    @Test func accountHomeIsPrivateAndSymlinksAreRejectedBeforeCreation() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let homes = root.appendingPathComponent("profiles")
        let home = try AntigravityCLI.prepareHome(UUID(), root: homes)
        let attrs = try FileManager.default.attributesOfItem(atPath: home.path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: homes)
        #expect(throws: (any Error).self) { try AntigravityCLI.prepareHome(UUID(), root: link) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: homes.path).count == 1)
    }

    @Test func signInSavesOnlyAfterOfficialProcessSucceedsAndUsesNamedProfile() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let cli = try script("printf '%s\\n' 'https://accounts.google.com/o/oauth2/v2/auth?state=fixture'\nIFS= read -r code\n[ \"$code\" = synthetic-code ]", in: root)
        let name = "cli-login-\(UUID())", defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let model = AntigravitySignIn(defaults: defaults, root: root.appendingPathComponent("profiles"), timeout: 3, executable: { cli })
        var saved: [AntigravityCLIProfile] = []
        model.start(name: "Work") { saved.append($0); return true }
        try await wait { model.authorizationURL != nil }
        #expect(AntigravityCLI.profiles(defaults: defaults).isEmpty)
        model.submit("synthetic-code")
        try await wait { !model.busy }
        #expect(model.error == nil)
        #expect(saved.count == 1)
        #expect(AntigravityCLI.profiles(defaults: defaults).first?.name == "Work")
    }

    @Test func cancelledSignInStopsItsProcessAndDoesNotSaveAnAccount() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let cli = try script("printf '%s' \"$$\" > pid\nprintf '%s\\n' 'https://accounts.google.com/o/oauth2/v2/auth?state=fixture'\nIFS= read -r code", in: root)
        let name = "cli-cancel-\(UUID())", defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let homes = root.appendingPathComponent("profiles")
        let model = AntigravitySignIn(defaults: defaults, root: homes, timeout: 3, executable: { cli })
        model.start(name: "Work") { _ in Issue.record("Cancelled sign-in must not complete"); return false }
        try await wait { model.authorizationURL != nil }
        let home = try #require(FileManager.default.contentsOfDirectory(at: homes, includingPropertiesForKeys: nil).first)
        let pid = try #require(Int32(String(contentsOf: home.appendingPathComponent("pid"), encoding: .utf8)))
        model.cancel()
        try await wait { !model.busy }
        #expect(AntigravityCLI.profiles(defaults: defaults).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: homes.path).isEmpty)
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
    }

    @Test func nativeSignInSheetRendersBeforeAndDuringGoogleAuthorization() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let cli = try script("printf '%s\\n' 'https://accounts.google.com/o/oauth2/v2/auth?state=fixture'\nIFS= read -r code", in: root)
        let name = "cli-render-\(UUID())", defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let model = AntigravitySignIn(defaults: defaults, root: root.appendingPathComponent("profiles"), timeout: 3, executable: { cli })
        let destination = try #require(ProcessInfo.processInfo.environment["AGENTNOTCH_RENDER_DIR"])
        try FileManager.default.createDirectory(atPath: destination, withIntermediateDirectories: true)
        for phase in ["start", "google"] {
            if phase == "google" {
                model.start(name: "Work") { _ in Issue.record("Rendering must not authorize an account"); return false }
                try await wait { model.authorizationURL != nil }
            }
            let view = AntigravityAccountSignInView(signIn: model, name: .constant("Work"), code: .constant(""),
                                                  onSuccess: { _ in true }, cancel: {})
                .background(Color(nsColor: .windowBackgroundColor))
            // ImageRenderer cannot render AppKit-backed secure fields or links. Render the actual hosting view.
            let host = NSHostingView(rootView: view)
            let size = host.fittingSize
            let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: 80, y: 80), size: size),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFrontRegardless()
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let png = try #require(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: destination).appendingPathComponent("signin-\(phase).png"))
            window.orderOut(nil); window.close()
            #expect(size.width == 440)
            #expect(size.height >= 140)
        }
        model.cancel()
        try await wait { !model.busy }
    }

    @Test func rejectedAdditionDoesNotSaveOrLeaveAnAuthenticatedProfile() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let cli = try script("printf '%s\\n' 'https://accounts.google.com/o/oauth2/v2/auth?state=fixture'\nIFS= read -r code", in: root)
        let name = "cli-reject-\(UUID())", defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let homes = root.appendingPathComponent("profiles")
        let model = AntigravitySignIn(defaults: defaults, root: homes, timeout: 3, executable: { cli })
        model.start(name: "Work") { _ in false }
        try await wait { model.authorizationURL != nil }
        model.submit("synthetic-code")
        try await wait { !model.busy }
        #expect(model.error != nil)
        #expect(AntigravityCLI.profiles(defaults: defaults).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: homes.path).isEmpty)
    }

    @Test func runnerHasBoundedOutputTimeoutAndRejectsMultilineCodes() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let command = AntigravityCLICommand()
        #expect(throws: (any Error).self) { try command.submit("one\ntwo") }
        let cli = try script("exec /bin/sleep 30", in: root)
        let start = Date()
        await #expect(throws: (any Error).self) {
            try await command.run(executable: cli, arguments: ["usage", "--json"], home: root, timeout: 0.1)
        }
        #expect(Date().timeIntervalSince(start) < 4)
        let overflow = try script("exec /usr/bin/printf '%2200000s' ''", in: root)
        await #expect(throws: (any Error).self) {
            try await AntigravityCLICommand().run(executable: overflow, arguments: ["usage", "--json"], home: root, timeout: 3)
        }
    }

    @Test func managedQuotaReadsUseSeparateHomesAndTargetOnlyTheSelectedAccount() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = AntigravityCLIProfile(id: UUID(), name: "Personal"), b = AntigravityCLIProfile(id: UUID(), name: "Work")
        let quotaB = Self.quota.replacingOccurrences(of: "\"remaining_fraction\":0,", with: "\"remaining_fraction\":0.9,")
        let cli = try script("""
        [ "$#" -eq 2 ] && [ "$1" = usage ] && [ "$2" = --json ] || exit 9
        case "$HOME" in
          */\(a.id.uuidString.lowercased())) printf '%s' '\(Self.quota)' ;;
          */\(b.id.uuidString.lowercased())) printf '%s' '\(quotaB)' ;;
          *) exit 8 ;;
        esac
        """, in: root)
        let sink = CLIReadings()
        await AntigravityCLI.readings(profiles: [a,b], matching: nil, executable: cli, root: root,
                                     stillActive: { _ in true }) { await sink.add($0) }
        let results = await sink.all()
        #expect(Set(results.compactMap(\.accountBinding)) == [a.key,b.key])
        #expect(results.first { $0.accountBinding == a.key }?.ring.weekly?.usedFraction == 1)
        #expect(abs((results.first { $0.accountBinding == b.key }?.ring.weekly?.usedFraction ?? 0) - 0.1) < 0.00001)
        let target = CLIReadings()
        await AntigravityCLI.readings(profiles: [a,b], matching: b.key, executable: cli, root: root,
                                     stillActive: { _ in true }) { await target.add($0) }
        #expect(await target.all().map(\.accountBinding) == [b.key])
        let revoked = CLIReadings()
        await AntigravityCLI.readings(profiles: [a,b], matching: nil, executable: cli, root: root,
                                     stillActive: { _ in false }) { await revoked.add($0) }
        #expect(await revoked.all().isEmpty)
    }

    @Test func removalWaitsForReadersAndCannotResurrectTheRemovedConnection() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = AntigravityCLIProfile(id: UUID(), name: "Personal"), b = AntigravityCLIProfile(id: UUID(), name: "Work")
        let home = try AntigravityCLI.prepareHome(a.id, root: root)
        let name = "cli-remove-\(UUID())", defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(try JSONEncoder().encode([a,b]), forKey: AntigravityCLI.profilesKey)
        let source = HeldCLIReadings(values: [try AntigravityCLI.parseUsage(Data(Self.quota.utf8), profile: a)])
        let store = UsageStore(providers: [source], savedReadings: defaults)
        #expect(store.antigravityAccounts.contains(a.key))
        #expect(store.antigravityAccounts.contains(b.key))
        store.refresh(.antigravity)
        for _ in 0..<100 {
            if await source.waiting() { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let removal = Task { try await store.removeSignedInAntigravityAccount(a.key, root: root) }
        try await wait { store.removingAntigravityAccount }
        #expect(FileManager.default.fileExists(atPath: home.path))
        await source.release()
        try await removal.value
        await store.refreshTask(for: .antigravity)?.value
        #expect(!FileManager.default.fileExists(atPath: home.path))
        #expect(!store.antigravityAccounts.contains(a.key))
        #expect(store.antigravityAccounts.contains(b.key))
        #expect(AntigravityCLI.profiles(defaults: defaults) == [b])
        #expect(store.antigravityAccounts.status(for: a.key).snapshot == nil)
        store.antigravityAccounts.readdRemoved()
        #expect(!store.antigravityAccounts.contains(a.key))
    }
}

private actor CLIReadings {
    private var values: [ProviderSnapshot] = []
    func add(_ value: ProviderSnapshot) { values.append(value) }
    func all() -> [ProviderSnapshot] { values }
}

private actor HeldCLIReadings: AntigravityAccountProvider {
    nonisolated let id = ProviderID.antigravity
    let values: [ProviderSnapshot]
    private var held = true
    private var waiter: CheckedContinuation<Void, Never>?
    init(values: [ProviderSnapshot]) { self.values = values }
    func fetch() async throws -> ProviderSnapshot { throw UsageProviderError.unavailable("fixture") }
    func fetchAccounts(matching key: String?, receive: @escaping @Sendable (ProviderSnapshot) async -> Void) async throws {
        if held { await withCheckedContinuation { waiter = $0 } }
        for value in values { await receive(value) }
    }
    func waiting() -> Bool { waiter != nil }
    func release() { held = false; waiter?.resume(); waiter = nil }
}
