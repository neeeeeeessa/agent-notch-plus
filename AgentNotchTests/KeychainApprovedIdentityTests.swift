import Foundation
import Testing
@testable import AgentNotch

@MainActor
struct KeychainApprovedIdentityTests {
    private nonisolated final class Probe: @unchecked Sendable {
        let raw = Data(#"{"claudeAiOauth":{"accessToken":"synthetic-access","refreshToken":"never-save-this","expiresAt":1700003600000}}"#.utf8)
        var foregroundAccount = "approved-account"
        var backgroundOutcome = KeychainDirectOutcome.interactionRefused
        var directAccounts: [String?] = []
        var toolAccounts: [String] = []
        var resolutions = 0
        var refused = false
        var approved = true
        var unlocked = true

        func reader(_ store: KeychainApprovedAccounts) -> KeychainAccessReader {
            KeychainAccessReader(
                approvedAccounts: store,
                isApproved: { _ in self.approved }, isRefused: { _ in self.refused },
                setRefused: { _, value in self.refused = value },
                directRead: { _, account, _, prompt in
                    self.directAccounts.append(account)
                    return prompt ? .data(self.raw, account: self.foregroundAccount) : self.backgroundOutcome
                },
                resolveAccount: { _ in self.resolutions += 1; return .ambiguous },
                isKeychainUnlocked: { self.unlocked },
                toolRead: { _, account in self.toolAccounts.append(account); return self.raw },
                now: { Date(timeIntervalSince1970: 1_700_000_000) })
        }
    }

    @Test func foregroundApprovalSurvivesRestartWithTwoDistinctAccounts() throws {
        let name = "approved-identity-\(UUID())", defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let probe = Probe()
        let foreground = probe.reader(KeychainApprovedAccounts(defaults: defaults))
        try foreground.requestForeground(service: "Claude Code-credentials")
        let stored = try JSONSerialization.data(withJSONObject: defaults.persistentDomain(forName: name) ?? [:])
        let text = String(decoding: stored, as: UTF8.self)
        #expect(text.contains("approved-account"))
        #expect(!text.contains("synthetic-access"))
        #expect(!text.contains("never-save-this"))

        let restarted = probe.reader(KeychainApprovedAccounts(defaults: defaults))
        let result = try #require(try restarted.data(service: "Claude Code-credentials", account: nil, dataProtection: false))
        #expect(String(decoding: result, as: UTF8.self).contains("synthetic-access"))
        #expect(!String(decoding: result, as: UTF8.self).contains("refreshToken"))
        #expect(probe.directAccounts.last! == "approved-account")
        #expect(probe.toolAccounts == ["approved-account"])
        #expect(probe.resolutions == 0)
        _ = try restarted.data(service: "Claude Code-credentials", account: nil, dataProtection: false)
        #expect(probe.toolAccounts.count == 1)
    }

    @Test func noApprovalStillRejectsAmbiguousAccounts() {
        let probe = Probe()
        #expect(throws: UsageProviderError.self) {
            try probe.reader(KeychainApprovedAccounts()).data(service: "Claude Code-credentials", account: nil, dataProtection: false)
        }
        #expect(probe.resolutions == 1)
        #expect(probe.toolAccounts.isEmpty)
    }

    @Test func anotherRequestedOrReturnedAccountIsNeverAccepted() throws {
        let probe = Probe(), store = KeychainApprovedAccounts()
        store.remember("approved-account", for: "Claude Code-credentials")
        #expect(throws: UsageProviderError.self) {
            try probe.reader(store).data(service: "Claude Code-credentials", account: "different-account", dataProtection: false)
        }
        #expect(probe.directAccounts.isEmpty)
        probe.backgroundOutcome = .data(probe.raw, account: "different-account")
        #expect(throws: UsageProviderError.self) {
            try probe.reader(store).data(service: "Claude Code-credentials", account: nil, dataProtection: false)
        }
        #expect(probe.toolAccounts.isEmpty)
    }

    @Test func missingApprovedAccountRequiresExplicitReconnection() throws {
        let probe = Probe(), store = KeychainApprovedAccounts()
        store.remember("old-account", for: "Claude Code-credentials")
        probe.backgroundOutcome = .missing
        #expect(throws: UsageProviderError.self) {
            try probe.reader(store).data(service: "Claude Code-credentials", account: nil, dataProtection: false)
        }
        #expect(probe.directAccounts.last! == "old-account")
        #expect(probe.resolutions == 0 && probe.toolAccounts.isEmpty)
        probe.foregroundAccount = "replacement-account"
        try probe.reader(store).requestForeground(service: "Claude Code-credentials")
        #expect(store.account(for: "Claude Code-credentials") == "replacement-account")
    }

    @Test func denialRevocationAndLockedKeychainStillBlockFallback() {
        for boundary in ["refused", "revoked", "locked"] {
            let probe = Probe(), store = KeychainApprovedAccounts()
            store.remember("approved-account", for: "Claude Code-credentials")
            probe.refused = boundary == "refused"
            probe.approved = boundary != "revoked"
            probe.unlocked = boundary != "locked"
            #expect(throws: UsageProviderError.self) {
                try probe.reader(store).data(service: "Claude Code-credentials", account: nil, dataProtection: false)
            }
            #expect(probe.toolAccounts.isEmpty)
        }
    }

    @Test func staleForegroundCompletionCannotReplaceNewerApprovedIdentity() throws {
        let sessions = KeychainSessionStore(), store = KeychainApprovedAccounts(), probe = Probe()
        let first = try #require(sessions.beginGrant(service: "Claude Code-credentials"))
        try sessions.completeGrant(first, raw: probe.raw, account: nil, dataProtection: false,
                                   now: Date(timeIntervalSince1970: 1_700_000_000),
                                   approvedSelection: (store, "older-account"))
        let second = try #require(sessions.beginGrant(service: "Claude Code-credentials"))
        try sessions.completeGrant(second, raw: probe.raw, account: nil, dataProtection: false,
                                   now: Date(timeIntervalSince1970: 1_700_000_000),
                                   approvedSelection: (store, "newer-account"))
        #expect(throws: UsageProviderError.self) {
            try sessions.completeGrant(first, raw: probe.raw, account: nil, dataProtection: false,
                                       now: Date(timeIntervalSince1970: 1_700_000_000),
                                       approvedSelection: (store, "older-account"))
        }
        #expect(store.account(for: "Claude Code-credentials") == "newer-account")
    }

    @Test func identitiesAreBoundedAndScopedByService() {
        let store = KeychainApprovedAccounts()
        store.remember("claude-account", for: "Claude Code-credentials")
        store.remember("codex-account", for: "Codex Auth")
        #expect(store.account(for: "Claude Code-credentials") == "claude-account")
        #expect(store.account(for: "Codex Auth") == "codex-account")
        for invalid in ["", "bad\nname", String(repeating: "a", count: 257)] {
            store.remember(invalid, for: "Claude Code-credentials")
            #expect(store.account(for: "Claude Code-credentials") == nil)
            #expect(store.account(for: "Codex Auth") == "codex-account")
        }
    }
}
