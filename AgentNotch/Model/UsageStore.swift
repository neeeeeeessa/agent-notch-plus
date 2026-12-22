import AppKit
import Foundation
import Network
import Observation
import os

/// Owns the providers, schedules refreshes and keeps the last good reading per account.
@Observable
final class UsageStore {
    private static let log = Logger(subsystem: "io.github.neeeeeeessa.AgentNotchPlus", category: "UsageStore")
    static let disconnectedStatus = "Disconnected"

    /// Regular polling cadence. Providers are cheap local reads plus one small HTTPS call.
    static let refreshInterval: TimeInterval = 60

    /// Anthropic returns 429 when usage is polled again within about two minutes.
    static let rateLimitDefaultCooldown: TimeInterval = 120
    static let rateLimitMinCooldown: TimeInterval = 30
    static let rateLimitMaxCooldown: TimeInterval = 900
    /// How long a fresh reading stays bright after a 429. Older readings dim without a new request.
    static let rateLimitedReadingGrace: TimeInterval = 300

    /// The repeating timer may fire up to its tolerance late, so a scheduled poll a little early is not skipped.
    static let scheduledPollSlack: TimeInterval = 10
    /// After the Mac wakes, a transient failure in this window gets one quick retry instead of waiting a full poll.
    static let wakeRecoveryWindow: TimeInterval = 30

    /// Shortest gap between scheduled polls of one account. Clicks, wake, and newly enabled accounts are not gated.
    /// Claude stays clear of Anthropic's ~2-minute 429 window; an isolated Antigravity read may spawn `antigravity acp`.
    static func minimumScheduledInterval(for slot: AccountSlotID) -> TimeInterval {
        switch slot.vendor {
        case .claude: 150
        case .antigravity where !slot.isPrimary: 180
        default: refreshInterval
        }
    }

    private(set) var statusesBySlot: [AccountSlotID: ProviderStatus] = [:]
    private(set) var refreshingSlots: Set<AccountSlotID> = []
    /// Showing an older reading because the owning tool's sign-in expired. Using that tool renews it.
    private(set) var awaitingOwnerToolSlots: Set<AccountSlotID> = []
    /// Last non-empty batch of limit transitions. Tests read this; the notch consumes `onLimitEvents`.
    private(set) var latestLimitEvents: [LimitEvent] = []
    /// Increments only when a transition is published, so a silent refresh is observable.
    private(set) var limitEventRevision = 0
    var onLimitEvents: ([LimitEvent]) -> Void = { _ in }

    private var providersBySlot: [AccountSlotID: any UsageProvider]
    private let gate = NSLock()
    /// `nil` at init means every injected provider (demo and existing tests). Live boot passes an explicit set.
    private var enabledSlots: Set<AccountSlotID>
    /// Bumped on revoke so a finished request cannot publish after disable or a later re-enable.
    private var requestGeneration: [AccountSlotID: UInt] = [:]
    /// Requests at or after this instant are allowed again. A 429 must not be retried immediately.
    private var cooldownUntil: [AccountSlotID: Date] = [:]
    /// Account key the cooldown was recorded for. A missing or nil entry cannot confirm the cooldown.
    private var cooldownBinding: [AccountSlotID: String?] = [:]
    private var timer: Timer?
    private var pausedSlots: Set<AccountSlotID> = []
    private var inFlight: [AccountSlotID: Task<Void, Never>] = [:]
    private var wakeObserver: NSObjectProtocol?
    /// Drops a rejected RAM sign-in. Defaults to the process session store. Tests pass a spy.
    private let revokeCredential: (AccountSlotID) -> Void
    /// Clock for rate-limit decisions. Tests pass a fake clock.
    private let now: () -> Date
    /// Where the last reading per provider survives a restart. nil keeps readings in RAM only.
    private let savedReadings: UserDefaults?
    static let savedReadingsKey = "lastReadings.v1"
    /// Shown from `savedReadings` and not yet replaced. No account key survives a restart, so these skip the account check.
    private var restored: Set<AccountSlotID> = []
    /// Primary Antigravity's saved reading from launch, kept until a live non-isolated read replaces it
    /// so a launch-time duplicate from an added account can be rolled back cleanly.
    private var restoredPrimaryAntigravity: ProviderSnapshot?
    private let antigravityRegistry: AntigravityAccountRegistry
    /// When the last fetch for each account started, by `now`. Gates scheduled isolated Antigravity spawns.
    private var lastAttemptAt: [AccountSlotID: Date] = [:]
    /// Transient failures before this instant get one quick retry. Set on wake.
    private var wakeRecoveryUntil: Date?
    private var wakeRetried: Set<AccountSlotID> = []
    /// nil until the network monitor reports its first path, so launch is not mistaken for a reconnect.
    private var networkSatisfied: Bool?
    /// Delay before the single post-wake retry. Tests shorten it.
    var wakeRetryDelay: TimeInterval = 6
    /// Debounce after the network comes back before stale or failed accounts refresh. Tests shorten it.
    var networkRecoveryDelay: TimeInterval = 2
    private let background = BackgroundWork()

    init(
        providers: [any UsageProvider],
        defaults: UserDefaults = .standard,
        enabledProviders: Set<ProviderID>? = nil,
        revokeCredential: @escaping (ProviderID) -> Void = { Keychain.clearApprovedSession(provider: $0) },
        now: @escaping () -> Date = { Date() },
        savedReadings: UserDefaults? = nil,
        enabledSlots: Set<AccountSlotID>? = nil,
        revokeSlotCredential: ((AccountSlotID) -> Void)? = nil,
        antigravityRegistry: AntigravityAccountRegistry = .shared
    ) {
        let bySlot = Dictionary(uniqueKeysWithValues: providers.map { ($0.slot, $0) })
        self.providersBySlot = bySlot
        self.revokeCredential = revokeSlotCredential ?? { slot in
            if slot.isPrimary {
                revokeCredential(slot.vendor)
            } else {
                Keychain.clearApprovedSession(slot: slot)
            }
        }
        self.now = now
        self.savedReadings = savedReadings
        self.antigravityRegistry = antigravityRegistry
        _ = defaults
        let enabled = enabledSlots ?? enabledProviders.map { Set($0.map(AccountSlotID.primary)) }
            ?? Set(bySlot.keys)
        self.enabledSlots = enabled
        let saved = loadSavedReadings()
        for slot in self.providersBySlot.keys {
            if enabled.contains(slot), let snapshot = saved[slot] {
                statusesBySlot[slot] = .ready(snapshot, stale: true)
                restored.insert(slot)
                if slot == .primary(.antigravity) {
                    restoredPrimaryAntigravity = snapshot
                }
            } else {
                statusesBySlot[slot] = enabled.contains(slot) ? .waiting : .failed(Self.disconnectedStatus)
            }
        }
    }

    deinit {
        background.cancelAll()
    }

    var isRefreshing: Bool { !refreshingSlots.isEmpty }

    func status(for slot: AccountSlotID) -> ProviderStatus {
        statusesBySlot[slot] ?? .waiting
    }

    var statuses: [ProviderID: ProviderStatus] {
        Dictionary(uniqueKeysWithValues: statusesBySlot.compactMap { slot, status in
            slot.isPrimary ? (slot.vendor, status) : nil
        })
    }

    var refreshing: Set<ProviderID> { Set(refreshingSlots.filter(\.isPrimary).map(\.vendor)) }
    var awaitingOwnerTool: Set<ProviderID> { Set(awaitingOwnerToolSlots.filter(\.isPrimary).map(\.vendor)) }

    func status(for provider: ProviderID) -> ProviderStatus { status(for: .primary(provider)) }
    func isAwaitingOwnerTool(_ slot: AccountSlotID) -> Bool { awaitingOwnerToolSlots.contains(slot) }
    func refreshTask(for provider: ProviderID) -> Task<Void, Never>? { refreshTask(for: .primary(provider)) }
    func refresh(_ provider: ProviderID, manual: Bool = false) { refresh(.primary(provider), manual: manual) }

    func registerProvider(_ provider: any UsageProvider) {
        guard providersBySlot[provider.slot] == nil else { return }
        providersBySlot[provider.slot] = provider
        statusesBySlot[provider.slot] = .failed(Self.disconnectedStatus)
    }

    func removeSlot(_ slot: AccountSlotID) {
        guard !slot.isPrimary else { return }
        gate.withLock { _ = enabledSlots.remove(slot) }
        revoke(slot)
        pausedSlots.remove(slot)
        providersBySlot.removeValue(forKey: slot)
        statusesBySlot.removeValue(forKey: slot)
    }

    /// Reauthentication waits for any renewal already using the same account directory.
    func pauseRefresh(for slot: AccountSlotID) -> Task<Void, Never>? {
        pausedSlots.insert(slot)
        background.cancelRetry(for: slot)
        return cancelRefresh(for: slot)
    }

    func resumeRefresh(for slot: AccountSlotID) {
        pausedSlots.remove(slot)
    }

    func resetReading(for slot: AccountSlotID) {
        guard providersBySlot[slot] != nil, isEnabled(slot) else { return }
        providersBySlot[slot]?.resetManualBackoff()
        revoke(slot, clearCredential: false)
        statusesBySlot[slot] = .waiting
    }

    /// Starts periodic polling and refreshes immediately.
    func start() {
        refreshAll()
        timer?.invalidate()
        let timer = Timer(timeInterval: Self.refreshInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshAll(scheduled: true) }
        }
        timer.tolerance = Self.scheduledPollSlack
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.handleWake() }
        }

        #if !AGENTNOTCH_DEMO
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.networkPathChanged(satisfied: satisfied) }
            }
        }
        background.setMonitor(monitor)
        monitor.start(queue: DispatchQueue(label: "io.github.neeeeeeessa.AgentNotchPlus.network", qos: .utility))
        #endif
    }

    /// The Mac woke. Refresh now, and give a transient failure in the next few seconds one quick retry,
    /// since Wi-Fi often reconnects just after the first request fails.
    func handleWake() {
        background.cancelAllRetries()
        wakeRecoveryUntil = now().addingTimeInterval(Self.wakeRecoveryWindow)
        wakeRetried.removeAll()
        refreshAll()
    }

    /// Called with each network path update. Only an unsatisfied-to-satisfied change refreshes, after a short debounce.
    func networkPathChanged(satisfied: Bool) {
        let previous = networkSatisfied
        networkSatisfied = satisfied
        if !satisfied {
            background.cancelNetworkRecovery()
            return
        }
        guard previous == false else { return }
        let delay = networkRecoveryDelay
        background.replaceNetworkRecovery(Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.networkSatisfied == true else { return }
            for slot in self.providersBySlot.keys where Self.needsRecovery(self.statusesBySlot[slot]) {
                self.refresh(slot)
            }
        })
    }

    /// A reading that is missing, stale, or failed. A fresh reading or a sign-in prompt is left alone.
    private static func needsRecovery(_ status: ProviderStatus?) -> Bool {
        switch status {
        case .none, .waiting, .failed, .ready(_, stale: true): true
        case .ready(_, stale: false), .needsAuth: false
        }
    }

    /// Network and transport failures. Sign-in, rate limits, and cancellation are not retried early.
    static func isTransientFailure(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        switch error as? UsageProviderError {
        case .badResponse, .unavailable, nil: return true
        case .needsAuth, .authenticationRejected, .rateLimited: return false
        }
    }

    private func scheduleWakeRetryIfNeeded(for slot: AccountSlotID, after error: Error) {
        guard let until = wakeRecoveryUntil, now() < until, Self.isTransientFailure(error),
            wakeRetried.insert(slot).inserted
        else { return }
        let delay = wakeRetryDelay
        background.replaceRetry(for: slot, Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.refresh(slot)
        })
    }

    /// Replaces the live allow-list. Revoked accounts drop in-flight work and snapshots. Newly allowed accounts refresh immediately.
    func setEnabledProviders(_ ids: Set<ProviderID>) {
        setEnabledSlots(enabledSlots.filter { !$0.isPrimary }.union(ids.map(AccountSlotID.primary)))
    }

    func setEnabledSlots(_ ids: Set<AccountSlotID>) {
        let previous: Set<AccountSlotID>
        gate.lock()
        previous = enabledSlots
        enabledSlots = ids.intersection(Set(providersBySlot.keys))
        let current = enabledSlots
        gate.unlock()
        for slot in providersBySlot.keys where previous.contains(slot) && !current.contains(slot) {
            revoke(slot)
        }
        for slot in providersBySlot.keys where current.contains(slot) && !previous.contains(slot) {
            refresh(slot, manual: slot.vendor == .antigravity)
        }
    }

    /// `scheduled` is the repeating timer. It skips accounts polled too recently for their provider.
    func refreshAll(manual: Bool = false, scheduled: Bool = false) {
        for slot in providersBySlot.keys where isEnabled(slot) {
            refresh(slot, manual: manual, scheduled: scheduled)
        }
    }

    func refreshTask(for slot: AccountSlotID) -> Task<Void, Never>? { inFlight[slot] }

    func refresh(_ slot: AccountSlotID, manual: Bool = false, scheduled: Bool = false) {
        guard let provider = providersBySlot[slot] else { return }
        guard isEnabled(slot), !pausedSlots.contains(slot) else { return }
        if scheduled, !manual, isScheduledPollTooSoon(slot, at: now()) {
            Self.log.debug("scheduled refresh skipped: \(slot.vendor.rawValue) polled recently")
            return
        }
        if manual { provider.resetManualBackoff() }
        if inFlight[slot] != nil {
            Self.log.debug("refresh skipped: one already in flight for \(slot.vendor.rawValue)")
            return
        }
        let current = now()
        if let until = cooldownUntil[slot], current < until {
            // A cooldown recorded for another account, or for one we cannot confirm, must not block the new account.
            let cooldownIsUnconfirmed: Bool
            if case .key(let key) = providersBySlot[slot]?.currentAccountBinding() {
                let stored = cooldownBinding[slot] ?? nil
                cooldownIsUnconfirmed = key == nil || stored == nil || stored != key
            } else {
                cooldownIsUnconfirmed = false
            }
            if cooldownIsUnconfirmed {
                statusesBySlot[slot] = .failed(Self.unconfirmedAccountStatus(for: slot))
                cooldownUntil[slot] = nil
                cooldownBinding.removeValue(forKey: slot)
            } else {
                // The poll is suppressed, but a reading past the grace window still has to dim.
                if case .ready(let snapshot, false) = statusesBySlot[slot],
                    current.timeIntervalSince(snapshot.fetchedAt) > Self.rateLimitedReadingGrace
                {
                    statusesBySlot[slot] = .ready(snapshot, stale: true)
                }
                Self.log.debug("refresh skipped: rate limit cooldown for \(slot.vendor.rawValue)")
                return
            }
        }
        let token = currentGeneration(slot)
        lastAttemptAt[slot] = current
        refreshingSlots.insert(slot)
        inFlight[slot] = Task { [weak self] in
            let outcome: Result<ProviderSnapshot, Error>
            do {
                outcome = .success(try await provider.fetch())
            } catch {
                outcome = .failure(error)
            }
            guard let self else { return }
            guard self.currentGeneration(slot) == token, self.isEnabled(slot) else {
                if !self.isEnabled(slot) {
                    self.antigravityRegistry.unregister(slot)
                }
                return
            }
            self.apply(outcome, for: slot)
            guard self.currentGeneration(slot) == token else { return }
            self.inFlight[slot] = nil
            self.refreshingSlots.remove(slot)
        }
    }

    /// A fresh reading younger than the provider's interval, or an isolated Antigravity attempt that recent.
    private func isScheduledPollTooSoon(_ slot: AccountSlotID, at current: Date) -> Bool {
        let threshold = Self.minimumScheduledInterval(for: slot) - Self.scheduledPollSlack
        func recent(_ date: Date) -> Bool {
            let age = current.timeIntervalSince(date)
            return age >= 0 && age < threshold
        }
        if case .ready(let snapshot, false) = statusesBySlot[slot], recent(snapshot.fetchedAt) { return true }
        // Failing or stale isolated Antigravity would otherwise start a CLI process every minute.
        if slot.vendor == .antigravity, !slot.isPrimary, let last = lastAttemptAt[slot], recent(last) { return true }
        return false
    }

    private func isEnabled(_ slot: AccountSlotID) -> Bool {
        gate.lock()
        defer { gate.unlock() }
        return enabledSlots.contains(slot)
    }

    private func currentGeneration(_ slot: AccountSlotID) -> UInt {
        gate.lock()
        defer { gate.unlock() }
        return requestGeneration[slot] ?? 0
    }

    @discardableResult
    private func cancelRefresh(for slot: AccountSlotID) -> Task<Void, Never>? {
        gate.withLock { requestGeneration[slot, default: 0] &+= 1 }
        let task = inFlight.removeValue(forKey: slot)
        task?.cancel()
        refreshingSlots.remove(slot)
        return task
    }

    private func revoke(_ slot: AccountSlotID, clearCredential: Bool = true) {
        if clearCredential {
            Keychain.clearApprovedSession(slot: slot)
            Keychain.resetBackoff(for: slot)
        }
        antigravityRegistry.unregister(slot)
        if slot == .primary(.antigravity) {
            restoredPrimaryAntigravity = nil
        }
        background.cancelRetry(for: slot)
        lastAttemptAt.removeValue(forKey: slot)
        wakeRetried.remove(slot)
        cancelRefresh(for: slot)
        cooldownUntil[slot] = nil
        cooldownBinding.removeValue(forKey: slot)
        statusesBySlot[slot] = .failed(Self.disconnectedStatus)
        latestLimitEvents.removeAll { $0.slot == slot }
        awaitingOwnerToolSlots.remove(slot)
        restored.remove(slot)
        saveReading(nil, for: slot)
    }

    private static func unconfirmedAccountStatus(for slot: AccountSlotID) -> String {
        "\(slot.vendor.displayName) account changed or could not be confirmed; waiting for a new reading"
    }

    private func apply(_ outcome: Result<ProviderSnapshot, Error>, for slot: AccountSlotID) {
        let previousStatus = statusesBySlot[slot]
        let previous = previousStatus?.snapshot
        switch outcome {
        case .success(let snapshot):
            guard snapshot.id == slot.vendor else { return }
            cooldownUntil[slot] = nil
            cooldownBinding.removeValue(forKey: slot)
            background.cancelRetry(for: slot)
            // An in-flight success can land after the signed-in account changed. Do not publish it.
            if case .key(let k) = providersBySlot[slot]?.currentAccountBinding(),
                k == nil || snapshot.accountBinding == nil || k != snapshot.accountBinding
            {
                statusesBySlot[slot] = .failed(Self.unconfirmedAccountStatus(for: slot))
                Self.log.notice("\(slot.vendor.rawValue, privacy: .public) usage dropped: account changed")
                break
            }
            // Primary Antigravity must not publish an isolated slot's account if the isolated slot registered mid-flight.
            if slot == .primary(.antigravity), antigravityRegistry.isIsolatedBinding(snapshot.accountBinding) {
                providersBySlot[slot]?.resetManualBackoff()
                if let previous, !antigravityRegistry.isIsolatedBinding(previous.accountBinding) {
                    statusesBySlot[slot] = .ready(previous, stale: true)
                    awaitingOwnerToolSlots.insert(slot)
                } else {
                    reconcileDuplicatePrimaryAntigravity(triggerRefresh: false)
                }
                break
            }
            // A successful read carries its own binding, so no second local auth read is needed.
            // Readings from different accounts must not produce exhausted or reset transitions.
            // A reading restored after a restart is not a baseline, so overnight resets do not announce on launch.
            let bindingMatches = previous?.accountBinding == snapshot.accountBinding
                && (slot.vendor != .antigravity || !slot.isPrimary || snapshot.accountBinding != nil)
            let sameAccount = !restored.contains(slot) && bindingMatches ? previous : nil
            let events = LimitEvent.detect(previous: sameAccount, current: snapshot, slot: slot, now: Date())
            statusesBySlot[slot] = .ready(snapshot, stale: snapshot.sourceIsStale)
            awaitingOwnerToolSlots.remove(slot)
            restored.remove(slot)
            saveReading(snapshot, for: slot)
            let hasPendingIsolatedAntigravity = {
                self.providersBySlot.keys.contains {
                    $0.vendor == .antigravity && !$0.isPrimary && self.isEnabled($0)
                        && self.antigravityRegistry.binding(for: $0) == nil
                }
            }
            if slot == .primary(.antigravity) {
                // Keep the launch baseline while any enabled isolated Antigravity slot has not yet registered its
                // account in this session, so a startup race can roll back cleanly once that isolated slot finishes.
                if !hasPendingIsolatedAntigravity() {
                    restoredPrimaryAntigravity = nil
                }
            } else if slot.vendor == .antigravity, let binding = snapshot.accountBinding {
                antigravityRegistry.register(binding, for: slot)
                let primary = AccountSlotID.primary(.antigravity)
                if let primarySnap = statusesBySlot[primary]?.snapshot,
                    antigravityRegistry.isIsolatedBinding(primarySnap.accountBinding)
                {
                    providersBySlot[primary]?.resetManualBackoff()
                    reconcileDuplicatePrimaryAntigravity(triggerRefresh: true)
                } else if !restored.contains(primary), !hasPendingIsolatedAntigravity() {
                    restoredPrimaryAntigravity = nil
                }
            }
            Self.log.notice("\(slot.vendor.rawValue, privacy: .public) usage ready")
            if !events.isEmpty {
                latestLimitEvents = events
                limitEventRevision += 1
                onLimitEvents(events)
            }
        case .failure(let error):
            let binding = providersBySlot[slot]?.currentAccountBinding() ?? .notApplicable
            let previousForAccount = previousReading(previous, for: slot, binding: binding)
            awaitingOwnerToolSlots.remove(slot)
            switch error {
            case UsageProviderError.authenticationRejected(let message):
                background.cancelRetry(for: slot)
                revokeCredential(slot)
                statusesBySlot[slot] = .needsAuth(message)
                restored.remove(slot)
                Self.log.notice("\(slot.vendor.rawValue, privacy: .public) usage needs authentication")
            case UsageProviderError.needsAuth(let message):
                background.cancelRetry(for: slot)
                revokeCredential(slot)
                // The last reading stays up, dated, until the owning tool renews its sign-in — unless
                // primary Antigravity was holding a duplicate reading from an added account.
                let isDuplicatePrimaryAntigravity = slot == .primary(.antigravity)
                    && previous.map { antigravityRegistry.isIsolatedBinding($0.accountBinding) } == true
                if isDuplicatePrimaryAntigravity {
                    reconcileDuplicatePrimaryAntigravity(triggerRefresh: false)
                } else if slot.isPrimary, let previous {
                    statusesBySlot[slot] = .ready(previous, stale: true)
                    awaitingOwnerToolSlots.insert(slot)
                } else {
                    statusesBySlot[slot] = .needsAuth(message)
                }
                Self.log.notice("\(slot.vendor.rawValue, privacy: .public) usage needs authentication")
            case UsageProviderError.rateLimited(let retryAfter):
                background.cancelRetry(for: slot)
                let current = now()
                let requested = retryAfter ?? Self.rateLimitDefaultCooldown
                let delay = min(max(requested, Self.rateLimitMinCooldown), Self.rateLimitMaxCooldown)
                cooldownUntil[slot] = current.addingTimeInterval(delay)
                switch binding {
                case .key(let k):
                    cooldownBinding.updateValue(k, forKey: slot)
                case .notApplicable:
                    cooldownBinding.removeValue(forKey: slot)
                }
                if let snapshot = previousForAccount {
                    // A 429 must not fade a reading that is still inside the grace window.
                    let agedOut = current.timeIntervalSince(snapshot.fetchedAt) > Self.rateLimitedReadingGrace
                    let stale = previousStatus?.isStale == true || snapshot.sourceIsStale || agedOut
                    statusesBySlot[slot] = .ready(snapshot, stale: stale)
                } else {
                    statusesBySlot[slot] = .failed(failureText(for: slot, previous: previous, binding: binding, fallback: UsageProviderError.rateLimited(retryAfter: retryAfter).message))
                }
                Self.log.notice("\(slot.vendor.rawValue, privacy: .public) usage rate limited")
            case let providerError as UsageProviderError:
                statusesBySlot[slot] = previousForAccount.map { .ready($0, stale: true) }
                    ?? .failed(failureText(for: slot, previous: previous, binding: binding, fallback: providerError.message))
                Self.log.notice("\(slot.vendor.rawValue, privacy: .public) usage failed: \(providerError.message, privacy: .public)")
                scheduleWakeRetryIfNeeded(for: slot, after: providerError)
            default:
                Self.log.error("\(slot.vendor.rawValue) refresh failed: \(error.localizedDescription)")
                statusesBySlot[slot] = previousForAccount.map { .ready($0, stale: true) }
                    ?? .failed(failureText(for: slot, previous: previous, binding: binding, fallback: "Couldn't read usage"))
                scheduleWakeRetryIfNeeded(for: slot, after: error)
            }
        }
    }

    /// Replaces a primary Antigravity duplicate of an isolated account with either its pre-launch
    /// saved reading or the sign-in prompt, then optionally re-polls for a non-isolated server.
    private func reconcileDuplicatePrimaryAntigravity(triggerRefresh: Bool) {
        let primary = AccountSlotID.primary(.antigravity)
        if let baseline = restoredPrimaryAntigravity {
            statusesBySlot[primary] = .ready(baseline, stale: true)
            awaitingOwnerToolSlots.insert(primary)
            restored.insert(primary)
            saveReading(baseline, for: primary)
        } else {
            statusesBySlot[primary] = .needsAuth(AntigravityProvider.openAntigravityMessage)
            awaitingOwnerToolSlots.remove(primary)
            restored.remove(primary)
            saveReading(nil, for: primary)
        }
        if triggerRefresh, isEnabled(primary), inFlight[primary] == nil {
            refresh(primary)
        }
    }

    /// Keeps a reading only when it still belongs to the account the provider would fetch.
    private func previousReading(_ previous: ProviderSnapshot?, for slot: AccountSlotID, binding: AccountBindingCheck)
        -> ProviderSnapshot?
    {
        if restored.contains(slot) { return previous }
        switch binding {
        case .notApplicable:
            return previous
        case .key(let key):
            guard let previous, let key, let bound = previous.accountBinding, key == bound else { return nil }
            return previous
        }
    }

    private func failureText(for slot: AccountSlotID, previous: ProviderSnapshot?, binding: AccountBindingCheck, fallback: String) -> String {
        if previous != nil, case .key = binding {
            return Self.unconfirmedAccountStatus(for: slot)
        }
        return fallback
    }

    private func loadSavedReadings() -> [AccountSlotID: ProviderSnapshot] {
        guard let data = savedReadings?.data(forKey: Self.savedReadingsKey),
            let decoded = try? JSONDecoder().decode([String: ProviderSnapshot].self, from: data)
        else { return [:] }
        var readings: [AccountSlotID: ProviderSnapshot] = [:]
        for (key, var snapshot) in decoded {
            guard let slot = AccountSlotID(rawValue: key), snapshot.id == slot.vendor else { continue }
            snapshot.account = nil
            snapshot.sessions = []
            readings[slot] = snapshot
        }
        return readings
    }

    /// Usage numbers and times only. Account names and live sessions are not written; the account key is never encoded.
    private func saveReading(_ snapshot: ProviderSnapshot?, for slot: AccountSlotID) {
        guard let savedReadings else { return }
        var readings = Dictionary(uniqueKeysWithValues: loadSavedReadings().map { ($0.key.rawValue, $0.value) })
        if var snapshot {
            snapshot.account = nil
            snapshot.sessions = []
            readings[slot.rawValue] = snapshot
        } else {
            readings.removeValue(forKey: slot.rawValue)
        }
        guard let data = try? JSONEncoder().encode(readings) else { return }
        savedReadings.set(data, forKey: Self.savedReadingsKey)
    }
}

/// Retry and network-recovery tasks plus the path monitor. Not actor-bound, so `deinit` can cancel them.
private nonisolated final class BackgroundWork: @unchecked Sendable {
    private let lock = NSLock()
    private var retries: [AccountSlotID: Task<Void, Never>] = [:]
    private var networkRecovery: Task<Void, Never>?
    private var monitor: NWPathMonitor?

    func replaceRetry(for slot: AccountSlotID, _ task: Task<Void, Never>) {
        lock.withLock { retries.updateValue(task, forKey: slot) }?.cancel()
    }

    func cancelRetry(for slot: AccountSlotID) {
        lock.withLock { retries.removeValue(forKey: slot) }?.cancel()
    }

    func cancelAllRetries() {
        let tasks = lock.withLock {
            let values = Array(retries.values)
            retries.removeAll()
            return values
        }
        tasks.forEach { $0.cancel() }
    }

    func replaceNetworkRecovery(_ task: Task<Void, Never>) {
        lock.withLock {
            let old = networkRecovery
            networkRecovery = task
            return old
        }?.cancel()
    }

    func cancelNetworkRecovery() {
        lock.withLock {
            let old = networkRecovery
            networkRecovery = nil
            return old
        }?.cancel()
    }

    func setMonitor(_ new: NWPathMonitor) {
        lock.withLock {
            let old = monitor
            monitor = new
            return old
        }?.cancel()
    }

    func cancelAll() {
        let (tasks, recovery, monitor) = lock.withLock {
            let state = (Array(retries.values), networkRecovery, monitor)
            retries.removeAll()
            networkRecovery = nil
            self.monitor = nil
            return state
        }
        tasks.forEach { $0.cancel() }
        recovery?.cancel()
        monitor?.cancel()
    }
}
