import CryptoKit
import Foundation
import Testing

@testable import AgentNotch

struct GrokProvidersTests {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("GrokProvidersTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func trustedIssuerAcceptsOneLiveEntryAndDropsRefreshToken() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("auth.json")
        let json = """
            {"https://auth.x.ai::synthetic-client":{"key":"access-synthetic","expires_at":"2099-01-01T00:00:00Z","refresh_token":"refresh-secret","oidc_client_id":"secret-client","email":"person@example.com","oidc_issuer":"https://auth.x.ai"}}
            """
        try Data(json.utf8).write(to: url)
        let session = try GrokBuildAuth.load(from: url, now: Date(timeIntervalSince1970: 1_700_000_000))
        #expect(session.accessToken == "access-synthetic")
        #expect(session.expiresAt == JSONDate.parse("2099-01-01T00:00:00Z"))
        let labels = Mirror(reflecting: session).children.compactMap(\.label)
        #expect(labels == ["accessToken", "expiresAt", "accountKey"])
        #expect(!String(describing: session).contains("refresh-secret"))
        #expect(!String(describing: session).contains("person@example.com"))
    }

    @Test func untrustedExpiredAndAmbiguousAuthNeedSignIn() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let rejected = [
            #"{"https://auth.x.ai.evil::id":{"key":"t","expires_at":"2099-01-01T00:00:00Z","oidc_issuer":"https://auth.x.ai"}}"#,
            #"{"https://auth.x.ai::id":{"key":"t","expires_at":"2099-01-01T00:00:00Z","oidc_issuer":"https://auth.x.ai.evil"}}"#,
            #"{"https://login.example::id":{"key":"t","expires_at":"2099-01-01T00:00:00Z"}}"#,
            #"{"https://auth.x.ai::id":{"key":"t","expires_at":"2000-01-01T00:00:00Z"}}"#,
            #"{"https://auth.x.ai::id":{"key":"t"}}"#,
            #"{"https://auth.x.ai::a":{"key":"t","expires_at":"2099-01-01T00:00:00Z"},"https://auth.x.ai::b":{"key":"u","expires_at":"2099-06-01T00:00:00Z"}}"#,
        ]
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("auth.json")
        for body in rejected {
            try Data(body.utf8).write(to: url)
            expectSignIn {
                try GrokBuildAuth.load(from: url, now: now)
            }
        }
        let seconds = #"{"https://auth.x.ai::id":{"key":"sec","expires_at":2000000000}}"#
        try Data(seconds.utf8).write(to: url)
        let fromSeconds = try GrokBuildAuth.load(from: url, now: now)
        #expect(fromSeconds.accessToken == "sec")
        #expect(fromSeconds.expiresAt == Date(timeIntervalSince1970: 2_000_000_000))
        let millis = #"{"https://auth.x.ai::id":{"key":"ms","expires_at":2000000000000}}"#
        try Data(millis.utf8).write(to: url)
        let fromMillis = try GrokBuildAuth.load(from: url, now: now)
        #expect(fromMillis.expiresAt == Date(timeIntervalSince1970: 2_000_000_000))
    }

    @Test func billingParserReadsWeeklyHeadlineAndProductRows() throws {
        let credits = """
            {"config":{"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","start":"2099-01-01T00:00:00Z","end":"2099-01-08T00:00:00Z"},"creditUsagePercent":36.5,"productUsage":[{"product":"GrokBuild","usagePercent":36.5}],"billingPeriodEnd":"2099-02-01T00:00:00Z"}}
            """
        let parsed = try GrokBuildUsage.parse(Data(credits.utf8))
        #expect(parsed.windows.count == 1)
        #expect(parsed.windows[0].id == "credits")
        #expect(parsed.windows[0].label == "Weekly allowance")
        #expect(abs(parsed.windows[0].usedFraction - 0.365) < 0.0001)
        #expect(parsed.windows[0].resetsAt == JSONDate.parse("2099-01-08T00:00:00Z"))
        #expect(parsed.billing.products.map(\.label) == ["Grok Build"])

        let fallbackReset = """
            {"config":{"creditUsagePercent":12,"billingPeriodEnd":"2099-03-01T00:00:00Z"}}
            """
        let fallback = try GrokBuildUsage.parse(Data(fallbackReset.utf8))
        #expect(fallback.windows[0].resetsAt == JSONDate.parse("2099-03-01T00:00:00Z"))
    }

    @Test func allowlistAcceptsExactGrokBillingURLOnly() {
        #expect(ProviderHTTP.allows(URL(string: "https://api.anthropic.com/api/oauth/usage")!))
        #expect(ProviderHTTP.allows(URL(string: "https://chatgpt.com/backend-api/wham/usage")!))
        #expect(ProviderHTTP.allows(URL(string: ProviderHTTP.grokBuildBillingURL)!))
        let rejected = [
            "https://cli-chat-proxy.grok.com/v1/billing?format=credits&extra=1",
            "https://cli-chat-proxy.grok.com/v1/billing?format=json",
            "https://cli-chat-proxy.grok.com/v1/billing?format=credits&format=credits",
            "https://cli-chat-proxy.grok.com/v1/billing",
            "http://cli-chat-proxy.grok.com/v1/billing?format=credits",
            "https://user:secret@cli-chat-proxy.grok.com/v1/billing?format=credits",
            "https://cli-chat-proxy.grok.com:443/v1/billing?format=credits",
            "https://cli-chat-proxy.grok.com/v1/billing?format=credits#frag",
            "https://cli-chat-proxy.grok.com.evil/v1/billing?format=credits",
            "https://api.anthropic.com/api/oauth/usage?leak=1",
            "https://cursor.com/api/usage-summary",
        ]
        for raw in rejected {
            #expect(ProviderHTTP.allows(URL(string: raw)!) == false)
        }
    }

    @Test func oldAllowListDoesNotAuthorizeNewProviders() {
        let name = "grok-providers-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        defaults.set(["claude", "cursor", "codex"], forKey: "usageAccessProviders")
        let preferences = Preferences(defaults: defaults)
        #expect(preferences.usageAccessProviders == [.claude, .codex])
        #expect(preferences.usageAccessProviders.contains(.grokBuild) == false)
    }

    private func expectSignIn(_ body: () throws -> Void) {
        do {
            try body()
            Issue.record("expected Grok CLI sign-in")
        } catch let error as UsageProviderError {
            #expect(error.message == GrokBuildAuth.needsSignIn)
        } catch {
            Issue.record("unexpected \(error)")
        }
    }

    private static let expiredAuth = #"{"https://auth.x.ai::id":{"key":"old","expires_at":"2000-01-01T00:00:00Z"}}"#
    private static let liveAuth = #"{"https://auth.x.ai::id":{"key":"renewed","expires_at":"2099-01-01T00:00:00Z"}}"#

    @Test func expiredTokenIsRenewedByTheCLIOnce() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("auth.json")
        try Data(Self.expiredAuth.utf8).write(to: url)
        let runs = Counter()
        let renewal = GrokCLIRenewal(runCLI: {
            runs.increment()
            try? Data(Self.liveAuth.utf8).write(to: url)
        })
        let provider = GrokBuildProvider(authURL: url, renewal: renewal)
        let session = try await provider.session()
        #expect(session.accessToken == "renewed")
        _ = try await provider.session()
        #expect(runs.value == 1)
    }

    @Test func liveTokenDoesNotLaunchTheCLI() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("auth.json")
        try Data(Self.liveAuth.utf8).write(to: url)
        let runs = Counter()
        let provider = GrokBuildProvider(authURL: url, renewal: GrokCLIRenewal(runCLI: { runs.increment() }))
        _ = try await provider.session()
        #expect(runs.value == 0)
    }

    @Test func signedOutCLIIsRetriedOnlyAfterTheWindow() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("auth.json")
        try Data(Self.expiredAuth.utf8).write(to: url)
        let runs = Counter()
        let clock = Counter()
        let renewal = GrokCLIRenewal(
            clock: { Date(timeIntervalSince1970: Double(clock.value)) },
            runCLI: { runs.increment() }
        )
        let provider = GrokBuildProvider(authURL: url, renewal: renewal)
        for _ in 0..<3 {
            await expectSignInAsync { _ = try await provider.session() }
        }
        #expect(runs.value == 1)
        clock.add(Int(GrokCLIRenewal.minInterval))
        await expectSignInAsync { _ = try await provider.session() }
        #expect(runs.value == 2)
    }

    private func jwt(sub: String?, email: String? = nil) -> String {
        func b64(_ s: String) -> String {
            Data(s.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        var pairs = [#""exp":4070908800"#]
        if let sub { pairs.append(#""sub":"\#(sub)""#) }
        if let email { pairs.append(#""email":"\#(email)""#) }
        return "\(b64(#"{"alg":"none"}"#)).\(b64("{\(pairs.joined(separator: ","))}")).sig"
    }

    @Test func cursorSessionDetectionAcceptsTrustedIssuerHashesSubjectAndIgnoresLegacyExpired() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("auth.json")
        let token = jwt(sub: "user-456")
        let validBody = """
            {
              "https://auth.x.ai::old":{"key":"old","expires_at":"2000-01-01T00:00:00Z"},
              "cursor::session":{
                "key":"\(token)",
                "refresh_token":"refresh-secret",
                "auth_mode":"oidc",
                "oidc_issuer":"https://cursor.com",
                "user_id":"fallback-id",
                "email":"person@example.com"
              }
            }
            """
        try Data(validBody.utf8).write(to: url)
        let info = try #require(GrokBuildAuth.cursorSessionInfo(from: url))
        let expected = SHA256.hash(data: Data("grok-cursor-sub:user-456".utf8))
            .map { String(format: "%02x", $0) }.joined()
        #expect(info.accountKey == expected)
        #expect(info.email == "person@example.com")
        #expect(!String(describing: info).contains("refresh-secret"))
        #expect(!String(describing: info).contains(token))
        #expect(GrokBuildAuth.hasUsableSignIn(at: url, now: Date(timeIntervalSince1970: 1_700_000_000)))

        let subdomainAndUserID = """
            {"cursor::session":{"key":"opaque-token","auth_mode":"oidc","oidc_issuer":"https://api.cursor.com","user_id":"user-789"}}
            """
        try Data(subdomainAndUserID.utf8).write(to: url)
        let subInfo = try #require(GrokBuildAuth.cursorSessionInfo(from: url))
        let subExpected = SHA256.hash(data: Data("grok-cursor-sub:user-789".utf8))
            .map { String(format: "%02x", $0) }.joined()
        #expect(subInfo.accountKey == subExpected)

        let rejected = [
            #"{"cursor::session":{"key":"t","auth_mode":"web_login","oidc_issuer":"https://cursor.com"}}"#,
            #"{"cursor::session":{"key":"t","auth_mode":"grok","oidc_issuer":"https://cursor.com"}}"#,
            #"{"cursor::session":{"key":"t","oidc_issuer":"https://cursor.com"}}"#,
            #"{"cursor::session":{"key":"","auth_mode":"oidc","oidc_issuer":"https://cursor.com"}}"#,
            #"{"cursor::session":{"key":"t","auth_mode":"oidc","oidc_issuer":"http://cursor.com"}}"#,
            #"{"cursor::session":{"key":"t","auth_mode":"oidc","oidc_issuer":"https://cursor.com.evil"}}"#,
            #"{"cursor::session":{"key":"t","auth_mode":"oidc","oidc_issuer":"https://notcursor.com"}}"#,
            #"{"cursor::session":{"key":"t","auth_mode":"oidc","oidc_issuer":"https://user@cursor.com"}}"#,
            #"{"cursor::session":{"key":"t","auth_mode":"oidc","oidc_issuer":"https://cursor.com:8443"}}"#,
            #"{"cursor::session":{"key":"t","auth_mode":"oidc","oidc_issuer":"https://cursor.com?x=1"}}"#,
        ]
        for body in rejected {
            try Data(body.utf8).write(to: url)
            #expect(GrokBuildAuth.cursorSessionInfo(from: url) == nil)
            #expect(GrokBuildAuth.hasUsableSignIn(at: url, now: Date(timeIntervalSince1970: 1_700_000_000)) == false)
        }
    }

    @Test func cliUsageParserHandlesPlanPeriodsPayAsYouGoAndNonOkStatuses() throws {
        let weekly = """
            {"status":"ok","plan":"Pro","period":"weekly","usedPercent":36.5,"resetsAt":"2099-01-08T00:00:00Z","payAsYouGo":{"mode":"limited","usedCents":1250,"limitCents":5000}}
            """
        let parsedWeekly = try GrokBuildUsage.parseCLIUsage(Data(weekly.utf8))
        #expect(parsedWeekly.tier == "Pro")
        #expect(parsedWeekly.windows.count == 1)
        #expect(parsedWeekly.windows[0].label == "Weekly allowance")
        #expect(parsedWeekly.windows[0].span == .weekly)
        #expect(abs(parsedWeekly.windows[0].usedFraction - 0.365) < 0.0001)
        #expect(parsedWeekly.windows[0].resetsAt == JSONDate.parse("2099-01-08T00:00:00Z"))
        #expect(parsedWeekly.billing.periodIsWeekly == true)
        #expect(parsedWeekly.billing.onDemandEnabled == true)
        #expect(parsedWeekly.billing.onDemandUsedCents == 1250)
        #expect(parsedWeekly.billing.onDemandCapCents == 5000)

        let monthly = """
            {"status":"ok","plan":"SUBSCRIPTION_TIER_SUPER_GROK","period":"monthly","usedPercent":115.5,"resetsAtMs":2000000000000,"payAsYouGo":{"mode":"disabled"}}
            """
        let parsedMonthly = try GrokBuildUsage.parseCLIUsage(Data(monthly.utf8))
        #expect(parsedMonthly.tier == "Super grok")
        #expect(parsedMonthly.windows[0].label == "Monthly allowance")
        #expect(parsedMonthly.windows[0].span == nil)
        #expect(abs(parsedMonthly.windows[0].usedFraction - 1.155) < 0.0001)
        #expect(parsedMonthly.windows[0].resetsAt == Date(timeIntervalSince1970: 2_000_000_000))
        #expect(parsedMonthly.billing.periodIsWeekly == false)
        #expect(parsedMonthly.billing.onDemandEnabled == false)
        #expect(parsedMonthly.billing.onDemandUsedCents == nil)
        #expect(parsedMonthly.billing.onDemandCapCents == nil)

        for unlimitedMode in ["unlimited", "noPersonalLimit"] {
            let body = #"{"status":"ok","plan":"<b>evil</b>","usedPercent":12,"payAsYouGo":{"mode":"\#(unlimitedMode)","usedCents":"320"}}"#
            let parsed = try GrokBuildUsage.parseCLIUsage(Data(body.utf8))
            #expect(parsed.tier == nil)
            #expect(parsed.windows[0].label == "Allowance")
            #expect(parsed.billing.onDemandEnabled == true)
            #expect(parsed.billing.onDemandUsedCents == 320)
            #expect(parsed.billing.onDemandCapCents == nil)
        }

        let unknownPayg = """
            {"status":"ok","usedPercent":0,"payAsYouGo":{"mode":"unknown","usedCents":true,"limitCents":-1}}
            """
        let parsedUnknown = try GrokBuildUsage.parseCLIUsage(Data(unknownPayg.utf8))
        #expect(parsedUnknown.billing.onDemandEnabled == nil)
        #expect(parsedUnknown.billing.onDemandUsedCents == nil)
        #expect(parsedUnknown.billing.onDemandCapCents == nil)

        for bad in [
            #"{"status":"ok","usedPercent":true}"#,
            #"{"status":"ok","usedPercent":-1}"#,
            #"{"status":"ok"}"#,
            #"{"status":"managedByTeam"}"#,
            #"{"status":"apiKey"}"#,
            #"{"status":"modelEndpoint"}"#,
            #"{"status":"selfMetered"}"#,
            #"{"status":"noBillingData"}"#,
            #"{"status":"unexpected"}"#,
            #"{}"#,
        ] {
            #expect(throws: UsageProviderError.self) {
                try GrokBuildUsage.parseCLIUsage(Data(bad.utf8))
            }
        }
    }

    @Test func cursorSessionProviderFetchesViaCLIAndBacksOffAfterAuthFailureUntilFileChangesOrManualReset() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("auth.json")
        let token = jwt(sub: "cursor-user-1", email: "cursor@example.test")
        try Data("""
            {"cursor::session":{"key":"\(token)","auth_mode":"oidc","oidc_issuer":"https://cursor.com"}}
            """.utf8).write(to: url)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)],
            ofItemAtPath: url.path
        )

        let clock = Counter()
        let calls = Counter()
        let shouldFailAuth = Flag()
        let renewal = GrokCLIRenewal(clock: { Date(timeIntervalSince1970: Double(clock.value)) })
        let sampleCLI = """
            {"status":"ok","plan":"Pro","period":"weekly","usedPercent":25,"resetsAt":"2099-01-08T00:00:00Z","payAsYouGo":{"mode":"disabled"}}
            """
        let provider = GrokBuildProvider(authURL: url, renewal: renewal) {
            calls.increment()
            if shouldFailAuth.value {
                throw UsageProviderError.needsAuth(GrokBuildAuth.needsSignIn)
            }
            return Data(sampleCLI.utf8)
        }

        let snapshot = try await provider.fetch()
        #expect(calls.value == 1)
        #expect(snapshot.account == "cursor@example.test")
        #expect(snapshot.plan == "Pro")
        #expect(snapshot.windows.first?.label == "Weekly allowance")
        #expect(abs((snapshot.windows.first?.usedFraction ?? 0) - 0.25) < 0.0001)
        #expect(snapshot.grokBilling?.onDemandEnabled == false)
        let expectedBinding = SHA256.hash(data: Data("grok-cursor-sub:cursor-user-1".utf8))
            .map { String(format: "%02x", $0) }.joined()
        #expect(snapshot.accountBinding == expectedBinding)

        shouldFailAuth.set(true)
        await expectSignInAsync { _ = try await provider.fetch() }
        #expect(calls.value == 2)

        // Repeated poll within minInterval with unchanged file skips CLI invocation.
        await expectSignInAsync { _ = try await provider.fetch() }
        #expect(calls.value == 2)

        // Modifying auth.json clears backoff immediately.
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_800_000_000)],
            ofItemAtPath: url.path
        )
        await expectSignInAsync { _ = try await provider.fetch() }
        #expect(calls.value == 3)

        // Manual reset clears backoff immediately.
        await expectSignInAsync { _ = try await provider.fetch() }
        #expect(calls.value == 3)
        provider.resetManualBackoff()
        await expectSignInAsync { _ = try await provider.fetch() }
        #expect(calls.value == 4)

        // Advancing past minInterval allows another attempt and clears backoff on success.
        shouldFailAuth.set(false)
        clock.add(Int(GrokCLIRenewal.minInterval))
        let recovered = try await provider.fetch()
        #expect(calls.value == 5)
        #expect(recovered.plan == "Pro")
    }

    private func expectSignInAsync(_ body: () async throws -> Void) async {
        do {
            try await body()
            Issue.record("expected Grok CLI sign-in")
        } catch let error as UsageProviderError {
            #expect(error.message == GrokBuildAuth.needsSignIn)
        } catch {
            Issue.record("unexpected \(error)")
        }
    }
}

private nonisolated final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { add(1) }
    func add(_ amount: Int) { lock.withLock { count += amount } }
}

private nonisolated final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool { lock.withLock { flag } }
    func set(_ newValue: Bool) { lock.withLock { flag = newValue } }
}
