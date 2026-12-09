import Foundation
import Observation
import ServiceManagement

nonisolated enum NotchEdge: String, CaseIterable, Identifiable {
    case right
    case left
    case top
    case bottom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .right: "Right"
        case .left: "Left"
        case .top: "Top"
        case .bottom: "Bottom"
        }
    }

    var detail: String {
        switch self {
        case .right: "Down the right-hand edge, clear of a Dock on that side."
        case .left: "Down the left-hand edge, clear of a Dock on that side."
        case .top: "Hanging from the menu bar, readings side by side."
        case .bottom: "A wide bar resting on top of the Dock, readings side by side."
        }
    }
}

nonisolated enum NotchVisibility: String, CaseIterable, Identifiable {
    case alwaysShow
    case onHover
    case hidden

    var id: String { rawValue }

    var title: String {
        switch self {
        case .alwaysShow: "Always show"
        case .onHover: "Show on hover"
        case .hidden: "Hide"
        }
    }

    var detail: String {
        switch self {
        case .alwaysShow: "The notch stays open with every reading visible."
        case .onHover: "A small pill at the screen edge that opens when you reach it."
        case .hidden:
            "Nothing on screen. Open Agent Notch Plus again from Applications to bring these settings back."
        }
    }
}

nonisolated enum AppPresence: String, CaseIterable, Identifiable {
    case dock
    case menuBar
    case hidden

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dock: "Dock"
        case .menuBar: "Menu bar"
        case .hidden: "Hidden"
        }
    }

    var detail: String {
        switch self {
        case .dock: "A normal app icon in the Dock while Agent Notch Plus is running."
        case .menuBar: "A small icon in the menu bar instead, and nothing in the Dock."
        case .hidden:
            "No icon anywhere. Open Agent Notch Plus again from Applications to bring these settings back."
        }
    }
}

/// User preferences, backed by UserDefaults and observable by the UI.
@Observable
final class Preferences {
    private enum Key {
        static let notchEdge = "notchEdge"
        static let notchVisibility = "notchVisibility"
        static let appPresence = "appPresence"
        #if AGENTNOTCH_DEMO
        static let hiddenProviders = "hiddenProviders"
        #endif
        /// Providers the user explicitly allowed to read an existing sign-in. Never derived from visibility.
        static let usageAccessProviders = "usageAccessProviders"
        static let connectedAccounts = "connectedAccounts.v1"
        static let enabledAccountSlots = "enabledAccountSlots.v1"
        static let hasLaunchedBefore = "hasLaunchedBefore"
        /// Set once the open-at-login question has been shown, whatever the answer.
        static let askedOpenAtLogin = "askedOpenAtLogin"
    }

    private let defaults: UserDefaults

    var notchEdge: NotchEdge {
        didSet { defaults.set(notchEdge.rawValue, forKey: Key.notchEdge) }
    }

    var notchVisibility: NotchVisibility {
        didSet { defaults.set(notchVisibility.rawValue, forKey: Key.notchVisibility) }
    }

    var appPresence: AppPresence {
        didSet { defaults.set(appPresence.rawValue, forKey: Key.appPresence) }
    }

    #if AGENTNOTCH_DEMO
    var hiddenProviders: Set<ProviderID> {
        didSet {
            defaults.set(hiddenProviders.map(\.rawValue).sorted(), forKey: Key.hiddenProviders)
        }
    }

    #endif

    private(set) var connectedAccounts: [ConnectedAccount] {
        didSet {
            if let data = try? JSONEncoder().encode(connectedAccounts) {
                defaults.set(data, forKey: Key.connectedAccounts)
            }
        }
    }

    private var allowedSlots: Set<AccountSlotID>

    var enabledAccountSlots: Set<AccountSlotID> {
        get { allowedSlots }
        set {
            let connected = Set(connectedAccounts.map(\.slot))
            allowedSlots = newValue.filter { $0.isPrimary || connected.contains($0) }
            defaults.set(allowedSlots.map(\.rawValue).sorted(), forKey: Key.enabledAccountSlots)
            defaults.set(usageAccessProviders.map(\.rawValue).sorted(), forKey: Key.usageAccessProviders)
        }
    }

    /// The legacy allow-list remains the source of truth for built-in accounts on startup.
    var usageAccessProviders: Set<ProviderID> {
        get { Set(allowedSlots.filter(\.isPrimary).map(\.vendor)) }
        set { enabledAccountSlots = allowedSlots.filter { !$0.isPrimary }.union(newValue.map(AccountSlotID.primary)) }
    }

    private struct StoredAccount: Decodable {
        let account: ConnectedAccount?

        init(from decoder: Decoder) {
            account = try? ConnectedAccount(from: decoder)
        }
    }

    /// Mirrors `SMAppService.mainApp`; writes register or unregister the login item.
    var opensAtLogin: Bool {
        didSet {
            guard opensAtLogin != oldValue else { return }
            do {
                if opensAtLogin {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
            } catch {
                loginItemError = error.localizedDescription
                opensAtLogin = SMAppService.mainApp.status == .enabled
            }
        }
    }

    private(set) var loginItemError: String?

    /// True until the open-at-login question has been shown. Never true when the login item is already on.
    var needsOpenAtLoginQuestion: Bool {
        !opensAtLogin && !defaults.bool(forKey: Key.askedOpenAtLogin)
    }

    func markOpenAtLoginAsked() {
        defaults.set(true, forKey: Key.askedOpenAtLogin)
    }

    let isFirstLaunch: Bool

    init(defaults: UserDefaults = .standard, loginItemEnabled: Bool = SMAppService.mainApp.status == .enabled) {
        self.defaults = defaults
        notchEdge = defaults.string(forKey: Key.notchEdge).flatMap(NotchEdge.init) ?? .right
        notchVisibility =
            defaults.string(forKey: Key.notchVisibility).flatMap(NotchVisibility.init)
            ?? .onHover
        appPresence = defaults.string(forKey: Key.appPresence).flatMap(AppPresence.init) ?? .menuBar
        #if AGENTNOTCH_DEMO
        let hidden = defaults.stringArray(forKey: Key.hiddenProviders) ?? []
        hiddenProviders = Set(hidden.compactMap(ProviderID.init))
        #endif
        let allowed = defaults.stringArray(forKey: Key.usageAccessProviders) ?? []
        let primary = allowed.compactMap(ProviderID.init).map(AccountSlotID.primary)
        let stored = defaults.data(forKey: Key.connectedAccounts)
            .flatMap { try? JSONDecoder().decode([StoredAccount].self, from: $0) } ?? []
        var connected: Set<AccountSlotID> = []
        connectedAccounts = stored.compactMap(\.account).filter {
            !$0.slot.isPrimary && connected.insert($0.slot).inserted
        }
        let added = (defaults.stringArray(forKey: Key.enabledAccountSlots) ?? [])
            .compactMap(AccountSlotID.init(rawValue:)).filter { connected.contains($0) }
        allowedSlots = Set(primary + added)
        opensAtLogin = loginItemEnabled
        isFirstLaunch = !defaults.bool(forKey: Key.hasLaunchedBefore)
        defaults.set(true, forKey: Key.hasLaunchedBefore)
    }

    var visibleProviders: [ProviderID] {
        #if AGENTNOTCH_DEMO
        ProviderID.allCases.filter { !hiddenProviders.contains($0) }
        #else
        ProviderID.allCases.filter { usageAccessProviders.contains($0) }
        #endif
    }

    func connectedAccounts(for vendor: ProviderID) -> [ConnectedAccount] {
        connectedAccounts.filter { $0.slot.vendor == vendor }
    }

    func allAccountSlots(for vendor: ProviderID) -> [AccountSlotID] {
        [.primary(vendor)] + connectedAccounts(for: vendor).map(\.slot)
    }

    var allAccountSlots: [AccountSlotID] {
        ProviderID.allCases.flatMap { allAccountSlots(for: $0) }
    }

    var visibleAccountSlots: [AccountSlotID] {
        #if AGENTNOTCH_DEMO
        visibleProviders.map(AccountSlotID.primary) + connectedAccounts.map(\.slot).filter { allowedSlots.contains($0) }
        #else
        allAccountSlots.filter { allowedSlots.contains($0) }
        #endif
    }

    func setAccountAccess(_ slot: AccountSlotID, allowed: Bool) {
        if allowed {
            enabledAccountSlots.insert(slot)
        } else {
            enabledAccountSlots.remove(slot)
        }
    }

    @discardableResult
    func addConnectedAccount(
        vendor: ProviderID, instanceID: String = UUID().uuidString.lowercased(),
        now: Date = Date(), enabled: Bool = true
    ) -> ConnectedAccount? {
        guard let slot = AccountSlotID(rawValue: "\(vendor.rawValue):\(instanceID)"),
            !connectedAccounts.contains(where: { $0.slot == slot })
        else { return nil }
        let account = ConnectedAccount(slot: slot, createdAt: now)
        connectedAccounts.append(account)
        if enabled { setAccountAccess(slot, allowed: true) }
        return account
    }

    func removeConnectedAccount(_ slot: AccountSlotID) {
        guard !slot.isPrimary else { return }
        connectedAccounts.removeAll { $0.slot == slot }
        setAccountAccess(slot, allowed: false)
    }

    func displayTitle(for slot: AccountSlotID, liveAccount: String? = nil) -> String {
        if slot.isPrimary { return slot.vendor.displayName }
        if let live = liveAccount?.trimmingCharacters(in: .whitespacesAndNewlines), !live.isEmpty { return live }
        let ordinal = 2 + (connectedAccounts(for: slot.vendor).firstIndex { $0.slot == slot } ?? 0)
        return "\(slot.vendor.displayName) \(ordinal)"
    }

    #if AGENTNOTCH_DEMO
    func setProvider(_ id: ProviderID, enabled: Bool) {
        if enabled {
            hiddenProviders.remove(id)
        } else {
            hiddenProviders.insert(id)
        }
    }

    #endif

    /// Grants or revokes live usage access and its notch circle.
    func setUsageAccess(_ id: ProviderID, allowed: Bool) {
        setAccountAccess(.primary(id), allowed: allowed)
    }
}
