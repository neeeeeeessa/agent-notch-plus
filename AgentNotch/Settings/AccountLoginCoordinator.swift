import AppKit
import Foundation
import Observation

@MainActor
@Observable
final class AccountLoginCoordinator {
    private struct Attempt {
        let slot: AccountSlotID
        let task: Task<Void, Never>
    }

    private let makeProvider: (AccountSlotID, AccountPaths) -> any UsageProvider

    init(makeProvider: @escaping (AccountSlotID, AccountPaths) -> any UsageProvider = {
        LiveUsageProviders.makeProvider(for: $0, paths: $1)
    }) {
        self.makeProvider = makeProvider
    }

    private var attempts: [ProviderID: Attempt] = [:]
    private(set) var errors: [ProviderID: String] = [:]

    func activeSlot(for vendor: ProviderID) -> AccountSlotID? { attempts[vendor]?.slot }

    @discardableResult
    func add(
        _ vendor: ProviderID, preferences: Preferences, store: UsageStore,
        runner: any AccountLoginPerforming, paths: AccountPaths
    ) -> Task<Void, Never>? {
        let instanceID = UUID().uuidString.lowercased()
        guard let slot = AccountSlotID(rawValue: "\(vendor.rawValue):\(instanceID)") else { return nil }
        return start(slot, adding: true, preferences: preferences, store: store, runner: runner, paths: paths)
    }

    @discardableResult
    func reconnect(
        _ slot: AccountSlotID, preferences: Preferences, store: UsageStore,
        runner: any AccountLoginPerforming, paths: AccountPaths
    ) -> Task<Void, Never>? {
        guard preferences.connectedAccounts.contains(where: { $0.slot == slot }) else { return nil }
        return start(slot, adding: false, preferences: preferences, store: store, runner: runner, paths: paths)
    }

    private func start(
        _ slot: AccountSlotID, adding: Bool, preferences: Preferences, store: UsageStore,
        runner: any AccountLoginPerforming, paths: AccountPaths
    ) -> Task<Void, Never>? {
        guard attempts[slot.vendor] == nil else { return nil }
        errors[slot.vendor] = nil
        let previousRefresh = adding ? nil : store.pauseRefresh(for: slot)
        let task = Task {
            defer {
                if !adding { store.resumeRefresh(for: slot) }
                attempts[slot.vendor] = nil
            }
            await previousRefresh?.value
            do {
                try Task.checkCancellation()
                try await runner.signIn(slot: slot)
                try Task.checkCancellation()
                if ProcessInfo.processInfo.environment["AGENTNOTCH_HEADLESS_TEST_HOST"] != "1"
                    && ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
                {
                    NSApp.activate()
                }
                if adding {
                    guard let instanceID = slot.instanceID,
                        preferences.addConnectedAccount(vendor: slot.vendor, instanceID: instanceID) != nil
                    else { throw UsageProviderError.unavailable("The new account could not be saved.") }
                    store.registerProvider(makeProvider(slot, paths))
                } else {
                    store.resetReading(for: slot)
                    preferences.setAccountAccess(slot, allowed: true)
                    store.resumeRefresh(for: slot)
                }
                store.setEnabledSlots(preferences.enabledAccountSlots)
                store.refresh(slot, manual: true)
            } catch {
                if adding {
                    await Task.detached { await runner.remove(slot: slot) }.value
                }
                if !Task.isCancelled, !(error is CancellationError) {
                    errors[slot.vendor] = (error as? UsageProviderError)?.message
                        ?? "Couldn’t sign in to \(slot.vendor.displayName)."
                }
            }
        }
        attempts[slot.vendor] = Attempt(slot: slot, task: task)
        return task
    }

    func cancel(_ vendor: ProviderID) {
        guard let attempt = attempts[vendor] else { return }
        attempt.task.cancel()
        Keychain.invalidatePendingGrant(slot: attempt.slot)
    }

    func cancelAll() {
        for vendor in attempts.keys { cancel(vendor) }
    }

    @discardableResult
    func remove(
        _ slot: AccountSlotID, preferences: Preferences, store: UsageStore, runner: any AccountLoginPerforming
    ) -> Task<Void, Never>? {
        guard !slot.isPrimary, preferences.connectedAccounts.contains(where: { $0.slot == slot }) else { return nil }
        let pending = attempts[slot.vendor].flatMap { $0.slot == slot ? $0.task : nil }
        if pending != nil { cancel(slot.vendor) }
        let refresh = store.refreshTask(for: slot)
        store.removeSlot(slot)
        preferences.removeConnectedAccount(slot)
        store.setEnabledSlots(preferences.enabledAccountSlots)
        errors[slot.vendor] = nil
        return Task {
            await pending?.value
            await refresh?.value
            await runner.remove(slot: slot)
        }
    }
}
