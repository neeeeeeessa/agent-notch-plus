import Foundation
import Observation

nonisolated protocol AntigravityAccountProvider: UsageProvider {
    func fetchAccounts(matching key: String?, receive: @escaping @Sendable (ProviderSnapshot) async -> Void) async throws
}

@MainActor @Observable
final class AntigravityAccounts {
    struct Account: Identifiable {
        let id: String
        let number: Int
        var label: String
        var customName: String?
        var displayName: String { customName ?? label }
        var status: ProviderStatus
        var hidden = false
        var removed = false
    }

    private struct Saved: Codable {
        let version: Int
        let accounts: [Record]
        let selectedKey: String?
    }
    private struct Record: Codable {
        let key: String
        let number: Int
        let label: String
        let customName: String?
        let snapshot: ProviderSnapshot?
        let hidden: Bool
        let removed: Bool
    }

    static let savedKey = "antigravityAccounts.v1"
    private(set) var accounts: [Account] = []
    private(set) var selectedKey: String?
    private let defaults: UserDefaults?
    private var restored: Set<String> = []
    private var epochs: [String: UInt] = [:]

    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        guard let data = defaults?.data(forKey: Self.savedKey), data.count <= 256 * 1024,
              let saved = try? JSONDecoder().decode(Saved.self, from: data), saved.version == 1 else { return }
        var seen = Set<String>()
        var numbers = Set<Int>()
        for item in saved.accounts.prefix(16) {
            guard let key = Self.key(item.key), seen.insert(key).inserted,
                  item.label.utf8.count <= 256, (1...16).contains(item.number),
                  numbers.insert(item.number).inserted else { continue }
            var snapshot = item.snapshot
            guard snapshot == nil || snapshot?.id == .antigravity else { continue }
            snapshot?.account = item.label
            snapshot?.accountBinding = key
            restored.insert(key)
            accounts.append(Account(id: key, number: item.number, label: item.label, customName: Self.validName(item.customName),
                                    status: snapshot.map { .ready($0, stale: true) } ?? .waiting,
                                    hidden: item.hidden, removed: item.removed))
        }
        accounts.sort { $0.number < $1.number }
        selectedKey = visible.first { $0.id == saved.selectedKey }?.id ?? visible.first?.id
    }

    nonisolated static func key(_ value: String?) -> String? {
        guard let value else { return nil }
        if AntigravityCLI.profileID(value) != nil { return value }
        let key = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty, key.utf8.count <= 256, key.contains("@"),
              !key.contains(where: { $0.isWhitespace || $0.isNewline || $0.asciiValue.map { $0 < 32 } == true }) else { return nil }
        return key
    }

    nonisolated static func binding(_ snapshot: ProviderSnapshot) -> String? {
        guard let binding = key(snapshot.accountBinding), let label = snapshot.account,
              !label.isEmpty, label.utf8.count <= 256 else { return nil }
        // A managed connection is bound to an immutable app-owned CLI profile, not an asserted email.
        if AntigravityCLI.profileID(binding) != nil { return binding }
        return key(label) == binding ? binding : nil
    }

    @discardableResult func register(_ profile: AntigravityCLIProfile) -> Bool {
        guard !accounts.contains(where: { $0.id == profile.key }) else { return true }
        guard let number = (1...16).first(where: { value in !accounts.contains { $0.number == value } }) else { return false }
        accounts.append(Account(id: profile.key, number: number, label: profile.name, status: .waiting))
        save()
        return true
    }

    var visible: [Account] { accounts.filter { !$0.hidden && !$0.removed } }
    var selected: Account? { visible.first { $0.id == selectedKey } ?? visible.first }

    func select(_ key: String) {
        guard visible.contains(where: { $0.id == key }) else { return }
        selectedKey = key
        save()
    }

    nonisolated private static func validName(_ value: String?) -> String? {
        guard let value else { return nil }
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 128,
              name.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return name
    }

    @discardableResult func rename(_ key: String, to value: String) -> Bool {
        guard let index = accounts.firstIndex(where: { $0.id == key && !$0.removed }) else { return false }
        let name = Self.validName(value)
        guard value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name != nil else { return false }
        accounts[index].customName = name
        save()
        return true
    }

    func status(for key: String) -> ProviderStatus { accounts.first { $0.id == key }?.status ?? .waiting }
    func contains(_ key: String) -> Bool { accounts.contains { $0.id == key && !$0.removed } }
    func generation(for key: String) -> UInt { epochs[key] ?? 0 }
    var generations: [String: UInt] { epochs }

    /// Binding is checked again here so injected readers and late results cannot cross accounts.
    func accept(_ snapshot: ProviderSnapshot) -> [LimitEvent] {
        guard snapshot.id == .antigravity, let key = Self.binding(snapshot) else { return [] }
        guard AntigravityCLI.profileID(key) == nil || contains(key) else { return [] }
        var events: [LimitEvent] = []
        if let index = accounts.firstIndex(where: { $0.id == key }) {
            guard !accounts[index].removed else { return [] }
            let previous = accounts[index].status.snapshot
            guard previous.map({ $0.fetchedAt <= snapshot.fetchedAt }) ?? true else { return [] }
            if !restored.contains(key), !snapshot.sourceIsStale {
                events = LimitEvent.detect(previous: previous, current: snapshot, now: Date()).map {
                    var event = $0
                    event.accountKey = key
                    return event
                }
            }
            accounts[index].label = snapshot.account ?? key
            accounts[index].status = .ready(snapshot, stale: snapshot.sourceIsStale)
        } else {
            guard accounts.count < 16 else { return [] }
            guard let number = (1...16).first(where: { value in !accounts.contains { $0.number == value } }) else { return [] }
            accounts.append(Account(id: key, number: number, label: snapshot.account ?? key,
                                    status: .ready(snapshot, stale: snapshot.sourceIsStale)))
        }
        if !snapshot.sourceIsStale { restored.remove(key) }
        save()
        return events
    }

    func markUnavailable(_ key: String? = nil, except fresh: Set<String> = [], generations: [String: UInt]? = nil) {
        for index in accounts.indices where (key == nil || accounts[index].id == key) && !fresh.contains(accounts[index].id) {
            if let generations, generation(for: accounts[index].id) != (generations[accounts[index].id] ?? 0) { continue }
            if let snapshot = accounts[index].status.snapshot {
                accounts[index].status = .ready(snapshot, stale: true)
            } else if AntigravityCLI.profileID(accounts[index].id) != nil {
                accounts[index].status = .failed("Usage is unavailable. Try refreshing; if it stays unavailable, remove this connection and sign in again.")
            }
        }
    }

    func setHidden(_ key: String, _ hidden: Bool) {
        guard let index = accounts.firstIndex(where: { $0.id == key }) else { return }
        accounts[index].hidden = hidden
        save()
    }

    func remove(_ key: String) {
        guard let index = accounts.firstIndex(where: { $0.id == key }) else { return }
        epochs[key, default: 0] &+= 1
        if AntigravityCLI.profileID(key) != nil { accounts.remove(at: index) }
        else {
            accounts[index].removed = true
            accounts[index].status = .waiting
        }
        save()
    }

    func readdRemoved() {
        for index in accounts.indices where accounts[index].removed && AntigravityCLI.profileID(accounts[index].id) == nil {
            epochs[accounts[index].id, default: 0] &+= 1
            accounts[index].removed = false
        }
        save()
    }

    func clear() {
        selectedKey = nil
        accounts.removeAll()
        restored.removeAll()
        defaults?.removeObject(forKey: Self.savedKey)
    }

    private func save() {
        selectedKey = selected?.id
        let records = accounts.map { account in
            var snapshot = account.status.snapshot
            snapshot?.account = nil
            snapshot?.sessions = []
            return Record(key: account.id, number: account.number, label: account.label, customName: account.customName,
                          snapshot: snapshot, hidden: account.hidden, removed: account.removed)
        }
        if let data = try? JSONEncoder().encode(Saved(version: 1, accounts: records, selectedKey: selectedKey)), data.count <= 256 * 1024 {
            defaults?.set(data, forKey: Self.savedKey)
        }
    }
}
