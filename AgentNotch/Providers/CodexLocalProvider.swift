import Foundation

nonisolated struct CodexLocalProvider: UsageProvider {
    var id: ProviderID { .codex }
    var slot: AccountSlotID = .primary(.codex)
    var authFileURL: URL? = nil
    var renewal: CodexCLIRenewal? = nil

    private static let usageURL = URL(string: "https://chatgpt.com/backend-api/wham/usage")!
    private static let resetCreditsURL = URL(string: ProviderHTTP.codexResetCreditsURL)!

    static let sessionLogScanningDisabled = "Session log scanning is disabled"

    private var authMessage: String {
        slot.isPrimary ? "Sign in to ChatGPT to read your usage" : "Sign in to ChatGPT in Settings to update your usage"
    }

    @concurrent
    func fetch() async throws -> ProviderSnapshot {
        do {
            return try await requiredSnapshot()
        } catch UsageProviderError.needsAuth(let message) where renewal != nil {
            // Only a file-backed sign-in is renewed. The CLI cannot renew a Keychain-only primary sign-in
            // from here, and that path keeps its own reconnect message.
            if let renewal, FileManager.default.fileExists(atPath: renewableAuthFile.path), await renewal.renew() {
                try Task.checkCancellation()
                return try await requiredSnapshot()
            }
            throw UsageProviderError.needsAuth(slot.isPrimary ? message : authMessage)
        } catch UsageProviderError.needsAuth where authFileURL != nil {
            throw UsageProviderError.needsAuth(authMessage)
        }
    }

    func resetManualBackoff() {
        Keychain.resetBackoff(for: slot)
        renewal?.resetBackoff()
    }

    /// The isolated slot's `auth.json`, or the default `~/.codex/auth.json` for the built-in account.
    private var renewableAuthFile: URL {
        authFileURL ?? Self.defaultAuthFile
    }

    static var defaultAuthFile: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".codex/auth.json")
    }

    private func requiredSnapshot() async throws -> ProviderSnapshot {
        guard let live = try await liveSnapshot() else {
            throw UsageProviderError.needsAuth(authMessage)
        }
        return live
    }

    func liveSnapshot() async throws -> ProviderSnapshot? {
        guard let blob = try authBlob(), let token = quotaAccessToken(in: blob) else { return nil }
        var headers = [
            "Authorization": "Bearer \(token)",
            "Accept": "application/json",
        ]
        let accountID = authAccountID(in: blob)
        if let accountID {
            headers["chatgpt-account-id"] = accountID
        }
        let data = try await ProviderHTTP.get(
            url: Self.usageURL,
            headers: headers,
            authFailed: authMessage
        )
        let usageObject = try ProviderJSON.object(data)
        var result = try snapshot(from: usageObject)
        let tokens = (try? ProviderJSON.object(blob))?["tokens"] as? [String: Any]
        let access = AccountIdentity.jwtClaims(token)
        let identity = AccountIdentity.jwtClaims(tokens?["id_token"] as? String)
        let profile = access?["https://api.openai.com/profile"] as? [String: Any]
        result.account = AccountIdentity.text(profile?["email"]) ?? AccountIdentity.text(identity?["email"])
        let subject = accountID ?? AccountIdentity.text(access?["sub"]) ?? AccountIdentity.text(identity?["sub"])
        result.accountBinding = subject.map { AccountIdentity.digest("codex:\($0)") }
        if shouldFetchResetCreditDetails(in: usageObject) {
            var creditHeaders = headers
            creditHeaders["originator"] = "Codex Desktop"
            creditHeaders["OAI-Product-Sku"] = "CODEX"
            do {
                let creditsData = try await ProviderHTTP.get(
                    url: Self.resetCreditsURL,
                    headers: creditHeaders,
                    authFailed: authMessage
                )
                if let detailed = parseResetCredits(from: try ProviderJSON.object(creditsData)) {
                    result.resetCredits = detailed
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Keep the primary usage snapshot and any summary available_count when detail fetch fails.
            }
        }
        return result
    }

    /// Rollout and state-database scanning is retired. This returns before any file access.
    func snapshotFromRollouts() throws -> ProviderSnapshot {
        throw UsageProviderError.unavailable(Self.sessionLogScanningDisabled)
    }

    func authBlob() throws -> Data? {
        let data = authFileData()
        if authFileURL != nil || data != nil { return data }
        return try Keychain.data(service: "Codex Auth", dataProtection: false)
    }

    func authFileData() -> Data? {
        if let authFileURL { return AccountPaths.readOwnedFile(authFileURL) }
        return try? Data(contentsOf: Self.defaultAuthFile)
    }

    /// Live quota calls accept only an OAuth access token. API keys are not sent to the usage endpoint.
    func quotaAccessToken(in data: Data?) -> String? {
        guard let data,
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let tokens = json["tokens"] as? [String: Any],
            let token = tokens["access_token"] as? String, !token.isEmpty
        else { return nil }
        return token
    }

    /// Legacy parser kept for the pure API-key test. Live fetch and auth checks do not call this.
    func authToken(in data: Data?) -> String? {
        guard let data,
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        if let tokens = json["tokens"] as? [String: Any],
            let token = tokens["access_token"] as? String, !token.isEmpty
        {
            return token
        }
        if let token = json["OPENAI_API_KEY"] as? String, !token.isEmpty {
            return token
        }
        return nil
    }

    func authAccountID(in data: Data?) -> String? {
        guard let data,
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let tokens = json["tokens"] as? [String: Any],
            let id = tokens["account_id"] as? String, !id.isEmpty
        else { return nil }
        return id
    }

    func rateLimits(in data: Data) -> [String: Any]? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        for line in lines.reversed() where line.contains("\"rate_limits\"") {
            guard let lineData = line.data(using: .utf8),
                let json = try? JSONSerialization.jsonObject(with: lineData),
                let found = firstRateLimits(json)
            else { continue }
            return found
        }
        return nil
    }

    private func firstRateLimits(_ value: Any) -> [String: Any]? {
        if let dict = value as? [String: Any] {
            if let nested = dict["rate_limits"] as? [String: Any] {
                return nested
            }
            for child in dict.values {
                if let found = firstRateLimits(child) { return found }
            }
        } else if let array = value as? [Any] {
            for child in array {
                if let found = firstRateLimits(child) { return found }
            }
        }
        return nil
    }

    func snapshot(from limits: [String: Any]) throws -> ProviderSnapshot {
        let nested = limits["rate_limit"] as? [String: Any] ?? limits
        var windows: [LimitWindow] = []
        let primary = nested["primary_window"] ?? nested["primary"] ?? limits["primary"]
        let secondary = nested["secondary_window"] ?? nested["secondary"] ?? limits["secondary"]
        if let window = window(id: "primary", from: primary) {
            windows.append(window)
        }
        if let window = window(id: "secondary", from: secondary) {
            windows.append(window)
        }
        guard !windows.isEmpty else {
            throw UsageProviderError.unavailable("ChatGPT reported no usage windows")
        }
        let plan = ((limits["plan_type"] as? String) ?? (nested["plan_type"] as? String))
            .flatMap { $0.isEmpty ? nil : $0 }
        let resetCredits = resetCreditsSummary(from: limits, nested: nested)
        return ProviderSnapshot(
            id: .codex,
            account: nil,
            plan: plan.map(ProviderJSON.capitalised),
            windows: windows,
            fetchedAt: Date(),
            resetCredits: resetCredits
        )
    }

    func shouldFetchResetCreditDetails(in usageObject: [String: Any]) -> Bool {
        let nested = usageObject["rate_limit"] as? [String: Any]
        if let summary = (usageObject["rate_limit_reset_credits"] as? [String: Any])
            ?? (nested?["rate_limit_reset_credits"] as? [String: Any]),
            let available = ProviderJSON.int(summary["available_count"])
        {
            return available > 0
        }
        return true
    }

    private func resetCreditsSummary(from limits: [String: Any], nested: [String: Any]) -> ResetCredits? {
        guard let summary = (limits["rate_limit_reset_credits"] as? [String: Any])
            ?? (nested["rate_limit_reset_credits"] as? [String: Any]),
            let available = ProviderJSON.int(summary["available_count"]),
            available >= 0
        else { return nil }
        return ResetCredits(availableCount: available)
    }

    func parseResetCredits(from object: [String: Any], now: Date = Date()) -> ResetCredits? {
        let hasCreditsKey = object["credits"] is [Any]
        let reportedCount = ProviderJSON.int(object["available_count"])
        guard hasCreditsKey || reportedCount != nil else { return nil }
        let rawList = (object["credits"] as? [Any]) ?? []
        var items: [ResetCredit] = []
        for (index, raw) in rawList.enumerated() {
            guard let entry = raw as? [String: Any] else { continue }
            if let status = (entry["status"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !status.isEmpty,
               status.lowercased() != "available"
            {
                continue
            }
            let expiresAt = parseDate(entry["expires_at"])
            if let expiresAt, expiresAt <= now { continue }
            let label = resetCreditLabel(entry)
            let rawID = (entry["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let id = (rawID?.isEmpty == false ? rawID! : "\(index)-\(label)-\(Int(expiresAt?.timeIntervalSince1970 ?? 0))")
            items.append(ResetCredit(id: id, label: label, expiresAt: expiresAt))
        }
        items.sort {
            ($0.expiresAt ?? .distantFuture) < ($1.expiresAt ?? .distantFuture)
        }
        let count = !items.isEmpty ? items.count : max(0, reportedCount ?? 0)
        return ResetCredits(availableCount: count, items: items)
    }

    private func resetCreditLabel(_ entry: [String: Any]) -> String {
        if let title = (entry["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !title.isEmpty
        {
            return title
        }
        let resetType = ((entry["reset_type"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        switch resetType {
        case "primary", "five_hour", "5h", "session":
            return "5-hour reset"
        case "secondary", "weekly", "seven_day", "7d":
            return "Weekly reset"
        case "full", "all", "both", "":
            return "Full reset"
        default:
            return ProviderJSON.capitalised(resetType.replacingOccurrences(of: "_", with: " "))
        }
    }

    private func parseDate(_ raw: Any?) -> Date? {
        if let text = raw as? String {
            return JSONDate.parse(text)
        }
        if let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            let value = number.doubleValue
            guard value.isFinite, value > 0 else { return nil }
            let seconds = value >= 100_000_000_000 ? value / 1000 : value
            return Date(timeIntervalSince1970: seconds)
        }
        return nil
    }

    func window(id: String, from raw: Any?) -> LimitWindow? {
        guard let object = raw as? [String: Any],
            let used = ProviderJSON.double(object["used_percent"])
        else { return nil }
        let minutes =
            ProviderJSON.int(object["window_minutes"])
            ?? ProviderJSON.int(object["window_duration_mins"])
            ?? ProviderJSON.int(object["limit_window_seconds"]).map { $0 / 60 }
        guard let minutes else { return nil }
        let resetRaw = ProviderJSON.double(object["resets_at"]) ?? ProviderJSON.double(object["reset_at"])
        let resets = resetRaw.map { Date(timeIntervalSince1970: $0) }
        return LimitWindow(
            id: id,
            label: label(minutes: minutes),
            usedFraction: used / 100,
            resetsAt: resets,
            span: minutes == 300 ? .session : minutes == 10080 ? .weekly : nil
        )
    }

    private func label(minutes: Int) -> String {
        switch minutes {
        case 300: "Current session"
        case 10080: "Weekly limit"
        default:
            if minutes % 1440 == 0 {
                "\(minutes / 1440) day limit"
            } else {
                "\(minutes / 60) hour limit"
            }
        }
    }
}


/// Lets the official Codex CLI renew its own sign-in. Agent Notch never reads or uses the refresh token:
/// `codex debug models` loads the signed-in config, which refreshes an expired access token as a side effect.
nonisolated final class CodexCLIRenewal: @unchecked Sendable {
    /// One attempt per window, so a signed-out CLI is not launched on every poll.
    static let minInterval: TimeInterval = 600

    /// nil is the built-in account in the default `~/.codex`. Its `config.toml` is never touched.
    let directory: URL?
    private let lock = NSLock()
    private var lastAttempt: Date?
    private let clock: @Sendable () -> Date
    private let runCLI: (@Sendable () async -> Void)?

    init(
        directory: URL?,
        clock: @escaping @Sendable () -> Date = { Date() },
        runCLI: (@Sendable () async -> Void)? = nil
    ) {
        self.directory = directory
        self.clock = clock
        self.runCLI = runCLI
    }

    /// A click or reconnect may run the CLI again before the window ends.
    func resetBackoff() {
        lock.withLock { lastAttempt = nil }
    }

    /// Returns false when an attempt already ran inside `minInterval`, or the CLI could not be started.
    func renew() async -> Bool {
        let now = clock()
        let allowed = lock.withLock {
            if let lastAttempt, now.timeIntervalSince(lastAttempt) < Self.minInterval { return false }
            lastAttempt = now
            return true
        }
        guard allowed else { return false }
        if let runCLI {
            await runCLI()
            return !Task.isCancelled
        }
        #if AGENTNOTCH_DEMO
        return false
        #else
        guard let exe = VendorAccountLoginRunner.executable(in: VendorAccountLoginRunner.codexCandidates)
        else { return false }
        var env = VendorAccountLoginRunner.basicEnvironment
        let cwd: URL
        if let directory {
            guard (try? VendorAccountLoginRunner.configureCodex(directory)) != nil else { return false }
            env["CODEX_HOME"] = directory.path
            cwd = directory
        } else {
            // Default CODEX_HOME. Nothing is written to `~/.codex`.
            let home = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".codex", isDirectory: true)
            cwd = FileManager.default.fileExists(atPath: home.path) ? home : FileManager.default.temporaryDirectory
        }
        try? await AccountCLI.run(exe, ["debug", "models"], in: cwd, env: env, timeout: .seconds(30))
        return !Task.isCancelled
        #endif
    }
}
