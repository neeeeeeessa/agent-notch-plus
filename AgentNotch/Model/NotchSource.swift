import Foundation

/// A provider can have several independently metered accounts on screen.
nonisolated enum NotchSource: Hashable, Sendable, Identifiable {
    case provider(ProviderID)
    case antigravityAccount(String)

    var id: String {
        switch self {
        case .provider(let id): id.rawValue
        case .antigravityAccount(let key): "antigravity:\(key)"
        }
    }

    var provider: ProviderID {
        switch self {
        case .provider(let id): id
        case .antigravityAccount: .antigravity
        }
    }

    var accountKey: String? {
        if case .antigravityAccount(let key) = self { return key }
        return nil
    }
}
