import AppKit
import Foundation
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

    init(
        providers: [any UsageProvider],
        defaults: UserDefaults = .standard,
        enabledProviders: Set<ProviderID>? = nil,
        revokeCredential: @escaping (ProviderID) -> Void = { Keychain.clearApprovedSession(provider: $0) },
        now: @escaping () -> Date = { Date() },
        savedReadings: UserDefaults? = nil,
        enabledSlots: Set<AccountSlotID>? = nil,
        revokeSlotCredential: ((AccountSlotID) -> Void)? = nil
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
        _ = defaults
        let enabled = enabledSlots ?? enabledProviders.map { Set($0.map(AccountSlotID.primary)) }
            ?? Set(bySlot.keys)
        self.enabledSlots = enabled
        let saved = loadSavedReadings()
        for slot in self.providersBySlot.keys {
            if enabled.contains(slot), let snapshot = saved[slot] {
                statusesBySlot[slot] = .ready(snapshot, stale: true)
                restored.insert(slot)
            } else {
                statusesBySlot[slot] = enabled.contains(slot) ? .waiting : .failed(Self.disconnectedStatus)
            }
        }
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
            Task { @MainActor [weak self] in self?.refreshAll() }
        }
        timer.tolerance = 10
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshAll() }
        }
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

    func refreshAll(manual: Bool = false) {
        for slot in providersBySlot.keys where isEnabled(slot) {
            refresh(slot, manual: manual)
        }
    }

    func refreshTask(for slot: AccountSlotID) -> Task<Void, Never>? { inFlight[slot] }

    func refresh(_ slot: AccountSlotID, manual: Bool = false) {
        guard let provider = providersBySlot[slot] else { return }
        guard isEnabled(slot), !pausedSlots.contains(slot) else { return }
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
        refreshingSlots.insert(slot)
        inFlight[slot] = Task { [weak self] in
            let outcome: Result<ProviderSnapshot, Error>
            do {
                outcome = .success(try await provider.fetch())
            } catch {
                outcome = .failure(error)
            }
            guard let self else { return }
            guard self.currentGeneration(slot) == token, self.isEnabled(slot) else { return }
            self.apply(outcome, for: slot)
            guard self.currentGeneration(slot) == token else { return }
            self.inFlight[slot] = nil
            self.refreshingSlots.remove(slot)
        }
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
        if clearCredential { Keychain.clearApprovedSession(slot: slot) }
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
            // An in-flight success can land after the signed-in account changed. Do not publish it.
            if case .key(let k) = providersBySlot[slot]?.currentAccountBinding(),
                k == nil || snapshot.accountBinding == nil || k != snapshot.accountBinding
            {
                statusesBySlot[slot] = .failed(Self.unconfirmedAccountStatus(for: slot))
                Self.log.notice("\(slot.vendor.rawValue, privacy: .public) usage dropped: account changed")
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
                revokeCredential(slot)
                statusesBySlot[slot] = .needsAuth(message)
                restored.remove(slot)
                Self.log.notice("\(slot.vendor.rawValue, privacy: .public) usage needs authentication")
            case UsageProviderError.needsAuth(let message):
                revokeCredential(slot)
                // The last reading stays up, dated, until the owning tool renews its sign-in.
                if slot.isPrimary, let previous {
                    statusesBySlot[slot] = .ready(previous, stale: true)
                    awaitingOwnerToolSlots.insert(slot)
                } else {
                    statusesBySlot[slot] = .needsAuth(message)
                }
                Self.log.notice("\(slot.vendor.rawValue, privacy: .public) usage needs authentication")
            case UsageProviderError.rateLimited(let retryAfter):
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
            default:
                Self.log.error("\(slot.vendor.rawValue) refresh failed: \(error.localizedDescription)")
                statusesBySlot[slot] = previousForAccount.map { .ready($0, stale: true) }
                    ?? .failed(failureText(for: slot, previous: previous, binding: binding, fallback: "Couldn't read usage"))
            }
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
