import Foundation

// Portions adapted from Codenotch, Copyright (c) 2026 Vinz, MIT License.
// Upstream pinned at https://github.com/vinzdg/codenotch/commit/6522e9f3ee0fe35d46e428b441e6e80b586eacbb
// The bundled notice is AgentNotch/Resources/Codenotch-LICENSE.txt.
// Access tokens are request-scoped. Refresh tokens are left to the CLI. Account labels stay in RAM.

nonisolated enum GrokBuildAuth {
    static let trustedIssuer = "https://auth.x.ai"
    static let cursorSessionKey = "cursor::session"
    static let needsSignIn = "Sign in with the Grok CLI to read Grok usage"
    static let maxBytes = 256 * 1024

    struct Session: Equatable {
        var accessToken: String
        var expiresAt: Date
        /// SHA-256 of the subject. The raw subject is never stored.
        var accountKey: String? = nil
    }

    struct CursorSessionInfo: Equatable, Sendable {
        var accountKey: String?
        var email: String?
    }

    static var defaultAuthURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".grok/auth.json")
    }

    static func load(from url: URL, now: Date = Date()) throws -> Session {
        let entry = try liveEntry(from: url, now: now)
        return Session(accessToken: entry.token, expiresAt: entry.expires, accountKey: accountKey(for: entry.token))
    }

    static func accountEmail(from url: URL, now: Date = Date(), matchingToken: String? = nil) -> String? {
        guard let entry = try? liveEntry(from: url, now: now),
            matchingToken == nil || entry.token == matchingToken else { return nil }
        return AccountIdentity.text(entry.fields["email"])
    }

    static func isTrustedCursorEntry(_ entry: [String: Any]) -> Bool {
        guard let token = entry["key"] as? String, !token.isEmpty else { return false }
        guard (entry["auth_mode"] as? String) == "oidc" else { return false }
        guard let issuer = entry["oidc_issuer"] as? String,
            let components = URLComponents(string: issuer),
            components.scheme?.lowercased() == "https",
            components.user == nil,
            components.password == nil,
            components.port == nil,
            components.query == nil,
            components.fragment == nil,
            let host = components.host?.lowercased(),
            host == "cursor.com" || (host.hasSuffix(".cursor.com") && host.count > ".cursor.com".count)
        else { return false }
        return true
    }

    static func cursorSessionInfo(from url: URL) -> CursorSessionInfo? {
        guard let data = AccountPaths.readOwnedFile(url, limit: maxBytes),
            let root = try? ProviderJSON.object(data),
            let entry = root[cursorSessionKey] as? [String: Any],
            isTrustedCursorEntry(entry),
            let token = entry["key"] as? String
        else { return nil }
        let claims = AccountIdentity.jwtClaims(token)
        let subject = AccountIdentity.text(claims?["sub"]) ?? AccountIdentity.text(entry["user_id"])
        let accountKey = subject.map { AccountIdentity.digest("grok-cursor-sub:\($0)") }
        let email = AccountIdentity.text(entry["email"]) ?? AccountIdentity.text(claims?["email"])
        return CursorSessionInfo(accountKey: accountKey, email: email)
    }

    static func hasUsableSignIn(at url: URL, now: Date = Date()) -> Bool {
        cursorSessionInfo(from: url) != nil || (try? load(from: url, now: now)) != nil
    }

    private static func liveEntry(from url: URL, now: Date) throws -> (token: String, expires: Date, fields: [String: Any]) {
        guard let data = AccountPaths.readOwnedFile(url, limit: maxBytes), let root = try? ProviderJSON.object(data) else {
            throw UsageProviderError.needsAuth(needsSignIn)
        }
        let live = root.compactMap { key, value -> (String, Date, [String: Any])? in
            guard let entry = value as? [String: Any], isTrusted(key: key, entry: entry),
                let token = entry["key"] as? String, !token.isEmpty,
                let expiresAt = expiry(entry["expires_at"]), expiresAt > now else { return nil }
            return (token, expiresAt, entry)
        }
        guard live.count == 1, let entry = live.first else {
            throw UsageProviderError.needsAuth(needsSignIn)
        }
        return entry
    }

    /// Hash only, so a subject from the access token never sits in the session or the UI.
    static func accountKey(for accessToken: String) -> String? {
        guard let sub = AccountIdentity.text(AccountIdentity.jwtClaims(accessToken)?["sub"]) else { return nil }
        return AccountIdentity.digest("grok-sub:\(sub)")
    }

    static func isTrusted(key: String, entry: [String: Any]) -> Bool {
        guard let separator = key.range(of: "::") else { return false }
        let issuer = String(key[..<separator.lowerBound])
        let clientID = String(key[separator.upperBound...])
        guard issuer == trustedIssuer, !clientID.isEmpty else { return false }
        if entry.keys.contains("oidc_issuer") {
            guard (entry["oidc_issuer"] as? String) == trustedIssuer else { return false }
        }
        return true
    }

    static func expiry(_ any: Any?) -> Date? {
        if let text = any as? String { return JSONDate.parse(text) }
        guard let number = any as? NSNumber else { return nil }
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        let raw = number.doubleValue
        guard raw.isFinite, raw > 0 else { return nil }
        let seconds = raw >= 100_000_000_000 ? raw / 1000 : raw
        return Date(timeIntervalSince1970: seconds)
    }


}

nonisolated enum GrokBuildUsage {
    /// Headline is only `creditUsagePercent`. Product rows are a breakdown, never a stand-in for that total.
    static func parse(_ data: Data) throws -> (windows: [LimitWindow], billing: GrokBilling, tier: String?) {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let config = root["config"] as? [String: Any]
        else { throw UsageProviderError.badResponse("unreadable Grok billing") }

        guard let overall = percentPoints(config["creditUsagePercent"]) else {
            throw UsageProviderError.unavailable("Grok billing did not report overall usage")
        }

        let period = config["currentPeriod"] as? [String: Any]
        let periodType = period?["type"] as? String
        let weekly = periodType?.contains("WEEKLY") == true
        let window = LimitWindow(
            id: "credits",
            label: weekly ? "Weekly allowance" : "Allowance",
            usedFraction: overall / 100,
            resetsAt: date(period?["end"]) ?? date(config["billingPeriodEnd"]),
            span: weekly ? .weekly : nil
        )
        let productRows = products(from: config["productUsage"])
        let billing = GrokBilling(
            products: productRows.rows,
            periodIsWeekly: periodType.map { $0.contains("WEEKLY") },
            periodStart: date(period?["start"]),
            periodEnd: date(period?["end"]),
            isUnifiedBilling: jsonBool(config["isUnifiedBillingUser"]),
            prepaidBalanceCents: cents(config["prepaidBalance"]),
            onDemandEnabled: jsonBool(root["on_demand_enabled"]),
            onDemandUsedCents: cents(config["onDemandUsed"]),
            onDemandCapCents: cents(config["onDemandCap"]),
            topUpMethod: (config["topUpMethod"] as? String).flatMap(topUpPhrase),
            omittedProducts: productRows.omitted,
            omittedProductPercent: productRows.omittedPercent,
            conflictingProducts: productRows.conflicting
        )
        let tier = (root["subscription_tier"] as? String).flatMap(tierPhrase)
        return ([window], billing, tier)
    }

    static func parseCLIUsage(_ data: Data) throws -> (windows: [LimitWindow], billing: GrokBilling, tier: String?) {
        guard let root = try? ProviderJSON.object(data),
            let status = root["status"] as? String
        else { throw UsageProviderError.badResponse("unreadable Grok CLI usage") }

        switch status {
        case "ok":
            guard let overall = percentPoints(root["usedPercent"]) else {
                throw UsageProviderError.unavailable("Grok usage did not report overall usage")
            }
            let period = (root["period"] as? String)?.lowercased()
            let label: String
            let span: LimitWindow.Span?
            let periodIsWeekly: Bool?
            switch period {
            case "weekly":
                label = "Weekly allowance"
                span = .weekly
                periodIsWeekly = true
            case "monthly":
                label = "Monthly allowance"
                span = nil
                periodIsWeekly = false
            default:
                label = "Allowance"
                span = nil
                periodIsWeekly = nil
            }
            let resetsAt = date(root["resetsAt"] ?? root["resetsAtMs"])
            let window = LimitWindow(
                id: "credits",
                label: label,
                usedFraction: overall / 100,
                resetsAt: resetsAt,
                span: span
            )
            let tier = cliPlanName(root["plan"])
            let payAsYouGo = root["payAsYouGo"] as? [String: Any]
            let onDemandEnabled: Bool?
            let onDemandUsedCents: Int64?
            let onDemandCapCents: Int64?
            switch payAsYouGo?["mode"] as? String {
            case "disabled":
                onDemandEnabled = false
                onDemandUsedCents = nil
                onDemandCapCents = nil
            case "limited":
                onDemandEnabled = true
                onDemandUsedCents = plainCents(payAsYouGo?["usedCents"])
                onDemandCapCents = plainCents(payAsYouGo?["limitCents"])
            case "unlimited", "noPersonalLimit":
                onDemandEnabled = true
                onDemandUsedCents = plainCents(payAsYouGo?["usedCents"])
                onDemandCapCents = nil
            default:
                onDemandEnabled = nil
                onDemandUsedCents = nil
                onDemandCapCents = nil
            }
            let billing = GrokBilling(
                products: [],
                periodIsWeekly: periodIsWeekly,
                periodStart: nil,
                periodEnd: resetsAt,
                isUnifiedBilling: nil,
                prepaidBalanceCents: nil,
                onDemandEnabled: onDemandEnabled,
                onDemandUsedCents: onDemandUsedCents,
                onDemandCapCents: onDemandCapCents,
                topUpMethod: nil
            )
            return ([window], billing, tier)
        case "managedByTeam":
            throw UsageProviderError.unavailable("Grok usage limits are managed by your team")
        case "apiKey":
            throw UsageProviderError.unavailable("Grok API key usage is not reported as a plan allowance")
        case "modelEndpoint", "selfMetered":
            throw UsageProviderError.unavailable("Custom model endpoint usage is not reported")
        case "noBillingData":
            throw UsageProviderError.unavailable("No Grok billing data available")
        default:
            throw UsageProviderError.badResponse("unreadable Grok CLI usage")
        }
    }

    static func humanize(_ name: String) -> String {
        var result = ""
        for character in name {
            if character.isUppercase, !result.isEmpty { result.append(" ") }
            result.append(character)
        }
        return result
    }

    private static let preferredProductKeys: Set<String> = ["GrokBuild", "GrokBot", "Cursor"]

    private static func products(from any: Any?) -> (rows: [UsageShare], omitted: Int, omittedPercent: Double, conflicting: [String]) {
        let rows: [Any]
        if let list = any as? [Any] {
            rows = list
        } else if let list = any as? [[String: Any]] {
            rows = list.map { $0 as Any }
        } else {
            return ([], 0, 0, [])
        }
        var firstPercent: [String: Double] = [:]
        var valid: [UsageShare] = []
        var conflicting: [String] = []
        var conflicted = Set<String>()
        for row in rows {
            guard let object = row as? [String: Any],
                let key = object["product"] as? String,
                isToken(key),
                let points = percentPoints(object["usagePercent"])
            else { continue }
            if let previous = firstPercent[key] {
                // A later copy with the same percent is ignored. A different percent makes the product ambiguous.
                if !conflicted.contains(key), abs(previous - points) > 0.0001 {
                    conflicting.append(productLabel(key))
                    conflicted.insert(key)
                    valid.removeAll { $0.id == key }
                }
                continue
            }
            firstPercent[key] = points
            valid.append(UsageShare(id: key, label: productLabel(key), percentOfAllowance: points))
        }
        guard valid.count > 8 else { return (valid, 0, 0, conflicting) }
        var chosen = Set<String>()
        for share in valid where preferredProductKeys.contains(share.id) {
            chosen.insert(share.id)
        }
        for share in valid where !chosen.contains(share.id) {
            guard chosen.count < 8 else { break }
            chosen.insert(share.id)
        }
        let kept = valid.filter { chosen.contains($0.id) }
        let omittedPercent = valid.reduce(0.0) { partial, share in
            chosen.contains(share.id) ? partial : partial + share.percentOfAllowance
        }
        return (kept, valid.count - kept.count, omittedPercent, conflicting)
    }

    private static func productLabel(_ key: String) -> String {
        switch key {
        case "GrokBuild": "Grok Build"
        case "GrokBot": "Grok Bot"
        case "Cursor": "Cursor"
        default: humanize(key)
        }
    }

    private static func percentPoints(_ any: Any?) -> Double? {
        guard let number = any as? NSNumber else { return nil }
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        let value = number.doubleValue
        // Above 10_000 is not a usable allowance figure: the headline becomes unavailable and the row is skipped.
        guard value.isFinite, value >= 0, value <= 10_000 else { return nil }
        return value
    }

    private static func jsonBool(_ any: Any?) -> Bool? {
        guard let number = any as? NSNumber else { return nil }
        guard CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    /// `{}` is zero cents. A missing key is nil. A negative amount is unknown.
    private static func cents(_ any: Any?) -> Int64? {
        guard let object = any as? [String: Any] else { return nil }
        if object.isEmpty { return 0 }
        return plainCents(object["val"])
    }

    private static func plainCents(_ any: Any?) -> Int64? {
        if let text = any as? String { return cents(text) }
        guard let number = any as? NSNumber else { return nil }
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        let value = number.doubleValue
        guard value.isFinite, value >= 0, let exact = Int64(exactly: value) else { return nil }
        return exact
    }

    /// 1–18 ASCII digits. A leading minus is not a sign; the amount is unknown.
    private static func cents(_ text: String) -> Int64? {
        guard (1...18).contains(text.count), text.allSatisfy({ $0.isASCII && $0 >= "0" && $0 <= "9" }) else {
            return nil
        }
        return Int64(text)
    }

    private static func topUpPhrase(_ raw: String) -> String? {
        if raw == "TOP_UP_METHOD_UNSPECIFIED" { return nil }
        guard raw.range(of: #"^TOP_UP_METHOD_[A-Z_]{1,48}$"#, options: .regularExpression) != nil else {
            return nil
        }
        return phrase(String(raw.dropFirst("TOP_UP_METHOD_".count)))
    }

    private static func tierPhrase(_ raw: String) -> String? {
        guard isToken(raw) else { return nil }
        let prefix = "SUBSCRIPTION_TIER_"
        let body = raw.hasPrefix(prefix) ? String(raw.dropFirst(prefix.count)) : raw
        guard !body.isEmpty else { return nil }
        return phrase(body)
    }

    private static func cliPlanName(_ any: Any?) -> String? {
        guard let raw = (any as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !raw.isEmpty, raw.count <= 64
        else { return nil }
        let hasForbidden = raw.unicodeScalars.contains { scalar in
            CharacterSet.controlCharacters.contains(scalar) || scalar == "<" || scalar == ">"
        }
        guard !hasForbidden else { return nil }
        if raw.hasPrefix("SUBSCRIPTION_TIER_") { return tierPhrase(raw) }
        return raw
    }

    private static func phrase(_ raw: String) -> String {
        ProviderJSON.capitalised(raw.lowercased().replacingOccurrences(of: "_", with: " "))
    }

    private static func isToken(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw.count <= 40 else { return false }
        return raw.allSatisfy { character in
            character.isLetter || character.isNumber || character == " " || character == "_" || character == "-"
        }
    }

    private static func date(_ any: Any?) -> Date? {
        GrokBuildAuth.expiry(any)
    }
}

/// Asks the Grok CLI to renew its own sign-in when the saved access token has expired.
/// The CLI stays the only reader and writer of its refresh token, so the app never races it on rotation.
nonisolated final class GrokCLIRenewal: @unchecked Sendable {
    static let shared = GrokCLIRenewal()
    /// One attempt per window, so a signed-out CLI is not launched on every poll.
    static let minInterval: TimeInterval = 600
    static let candidatePaths = [
        "/opt/homebrew/bin/grok",
        "/usr/local/bin/grok",
        NSHomeDirectory() + "/.local/bin/grok",
    ]

    private let lock = NSLock()
    private var lastAttempt: Date?
    private var lastCLIAuthFailure: (at: Date, modDate: Date?, accountKey: String?)?
    private let clock: @Sendable () -> Date
    private let runCLI: (@Sendable () -> Void)?
    private let grokHome: URL?

    init(
        clock: @escaping @Sendable () -> Date = { Date() },
        runCLI: (@Sendable () -> Void)? = nil,
        grokHome: URL? = nil
    ) {
        self.clock = clock
        self.runCLI = runCLI
        self.grokHome = grokHome
    }

    private static func modificationDate(of url: URL) -> Date? {
        var copy = url
        copy.removeAllCachedResourceValues()
        return try? copy.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    func shouldSkipCLIUsage(authURL: URL, accountKey: String?) -> Bool {
        let now = clock()
        let modDate = Self.modificationDate(of: authURL)
        return lock.withLock {
            guard let failure = lastCLIAuthFailure else { return false }
            return now.timeIntervalSince(failure.at) < Self.minInterval
                && failure.modDate == modDate
                && failure.accountKey == accountKey
        }
    }

    func recordCLIUsageAuthFailure(authURL: URL, accountKey: String?) {
        let now = clock()
        let modDate = Self.modificationDate(of: authURL)
        lock.withLock {
            lastCLIAuthFailure = (at: now, modDate: modDate, accountKey: accountKey)
        }
    }

    func clearCLIUsageAuthFailure() {
        lock.withLock { lastCLIAuthFailure = nil }
    }

    func resetCLIUsageBackoff() {
        clearCLIUsageAuthFailure()
    }

    /// Reads plan usage via Grok 2.0+'s official `grok usage --json` command, leaving refresh tokens to the CLI.
    func fetchCLIUsage(authMessage: String) async throws -> Data {
        #if AGENTNOTCH_DEMO
        throw UsageProviderError.unavailable("Demo mode does not access accounts")
        #else
        guard let exe = VendorAccountLoginRunner.executable(in: Self.candidatePaths) else {
            throw UsageProviderError.unavailable("Install the Grok CLI to read Grok usage.")
        }
        var env = VendorAccountLoginRunner.basicEnvironment
        env["GROK_SHARED_DAEMON"] = "0"
        let cwd: URL
        if let grokHome {
            env["GROK_HOME"] = grokHome.path
            cwd = grokHome
        } else {
            let defaultDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".grok", isDirectory: true)
            cwd = FileManager.default.fileExists(atPath: defaultDir.path) ? defaultDir : FileManager.default.temporaryDirectory
        }
        let result = try await AccountCLI.capture(exe, ["usage", "--json"], in: cwd, env: env, timeout: .seconds(45))
        if result.status == 0 {
            return result.stdout
        }
        let stderr = String(decoding: result.stderr, as: UTF8.self).lowercased()
        if stderr.contains("not signed in")
            || stderr.contains("rejected or has expired")
            || stderr.contains("run `grok login`")
            || stderr.contains("not logged in")
        {
            throw UsageProviderError.needsAuth(authMessage)
        }
        if stderr.contains("timed out") {
            throw UsageProviderError.unavailable("Timed out reading Grok usage.")
        }
        if stderr.contains("can't show your plan's usage") || stderr.contains("can't report usage") {
            throw UsageProviderError.unavailable("This Grok CLI version cannot report plan usage.")
        }
        throw UsageProviderError.badResponse("Grok CLI failed (exit \(result.status)).")
        #endif
    }

    /// Returns false when an attempt already ran inside `minInterval`.
    func renew() async -> Bool {
        let now = clock()
        let allowed: Bool = lock.withLock {
            if let last = lastAttempt, now.timeIntervalSince(last) < Self.minInterval { return false }
            lastAttempt = now
            return true
        }
        guard allowed else { return false }
        if let runCLI {
            await Task.detached { runCLI() }.value
        } else if let grokHome {
            #if !AGENTNOTCH_DEMO
            if let exe = VendorAccountLoginRunner.executable(in: Self.candidatePaths) {
                var env = VendorAccountLoginRunner.basicEnvironment
                env["GROK_HOME"] = grokHome.path
                try? await AccountCLI.run(exe, ["models"], in: grokHome, env: env, timeout: .seconds(30))
            }
            #endif
        } else {
            await Task.detached { Self.runModelsCommand() }.value
        }
        return true
    }

    /// `grok models` sends no prompt. Loading the signed-in config renews an expired token as a side effect.
    static func runModelsCommand() {
        guard let path = candidatePaths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return
        }
        _ = LocalSecurityTool.run(
            executable: URL(fileURLWithPath: path),
            arguments: ["models"],
            options: LocalSecurityTool.Options(timeout: 30)
        )
    }
}

/// Reads the shared Grok allowance with the CLI access token. Never reads the refresh token;
/// an expired token is renewed by the CLI itself through `GrokCLIRenewal`.
nonisolated struct GrokBuildProvider: UsageProvider {
    var id: ProviderID { .grokBuild }
    var slot: AccountSlotID
    var authURL: URL
    var renewal: GrokCLIRenewal
    var cliUsageFetch: (@Sendable () async throws -> Data)?

    static let billingURL = URL(string: ProviderHTTP.grokBuildBillingURL)!

    init(
        authURL: URL = GrokBuildAuth.defaultAuthURL,
        renewal: GrokCLIRenewal = .shared,
        slot: AccountSlotID = .primary(.grokBuild),
        cliUsageFetch: (@Sendable () async throws -> Data)? = nil
    ) {
        self.slot = slot
        self.authURL = authURL
        self.renewal = renewal
        self.cliUsageFetch = cliUsageFetch
    }

    private var authMessage: String {
        slot.isPrimary ? GrokBuildAuth.needsSignIn : "Sign in to Grok in Settings to update your usage"
    }

    func currentAccountBinding() -> AccountBindingCheck {
        if let cursor = GrokBuildAuth.cursorSessionInfo(from: authURL) {
            return .key(cursor.accountKey)
        }
        return .key((try? GrokBuildAuth.load(from: authURL))?.accountKey)
    }

    func resetManualBackoff() {
        renewal.resetCLIUsageBackoff()
    }

    /// The saved session, or the one the CLI writes after renewing an expired token.
    func session() async throws -> GrokBuildAuth.Session {
        if let session = try? GrokBuildAuth.load(from: authURL) { return session }
        if !slot.isPrimary && !FileManager.default.fileExists(atPath: authURL.path) {
            throw UsageProviderError.needsAuth(authMessage)
        }
        _ = await renewal.renew()
        return try GrokBuildAuth.load(from: authURL)
    }

    @concurrent
    func fetch() async throws -> ProviderSnapshot {
        if let cursor = GrokBuildAuth.cursorSessionInfo(from: authURL) {
            if renewal.shouldSkipCLIUsage(authURL: authURL, accountKey: cursor.accountKey) {
                throw UsageProviderError.needsAuth(authMessage)
            }
            let data: Data
            do {
                if let cliUsageFetch {
                    data = try await cliUsageFetch()
                } else {
                    data = try await renewal.fetchCLIUsage(authMessage: authMessage)
                }
            } catch UsageProviderError.needsAuth(let message) {
                renewal.recordCLIUsageAuthFailure(authURL: authURL, accountKey: cursor.accountKey)
                throw UsageProviderError.needsAuth(slot.isPrimary ? message : authMessage)
            }
            renewal.clearCLIUsageAuthFailure()
            let parsed = try GrokBuildUsage.parseCLIUsage(data)
            let current = GrokBuildAuth.cursorSessionInfo(from: authURL)
            return ProviderSnapshot(
                id: id,
                account: current?.email ?? cursor.email,
                plan: parsed.tier,
                windows: parsed.windows,
                fetchedAt: Date(),
                sourceIsStale: false,
                grokBilling: parsed.billing,
                accountBinding: current?.accountKey ?? cursor.accountKey
            )
        }

        let session: GrokBuildAuth.Session
        do {
            session = try await self.session()
        } catch UsageProviderError.needsAuth(let message) {
            throw UsageProviderError.needsAuth(slot.isPrimary ? message : authMessage)
        }
        let account = GrokBuildAuth.accountEmail(from: authURL, matchingToken: session.accessToken)
        let data = try await ProviderHTTP.get(
            url: Self.billingURL,
            headers: [
                "Authorization": "Bearer \(session.accessToken)",
                "X-XAI-Token-Auth": "xai-grok-cli",
                "Accept": "application/json",
            ],
            authFailed: authMessage
        )
        let parsed = try GrokBuildUsage.parse(data)
        return ProviderSnapshot(
            id: id,
            account: account,
            plan: parsed.tier,
            windows: parsed.windows,
            fetchedAt: Date(),
            sourceIsStale: false,
            grokBilling: parsed.billing,
            accountBinding: session.accountKey
        )
    }
}
