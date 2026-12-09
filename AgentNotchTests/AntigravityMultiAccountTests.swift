import AppKit
import Foundation
import SwiftUI
import Testing
@testable import AgentNotch

@MainActor
struct AntigravityMultiAccountTests {
    private func snapshot(_ email: String, _ used: Double, at date: Date = Date()) -> ProviderSnapshot {
        ProviderSnapshot(id: .antigravity, account: email, plan: "Pro",
                         windows: [LimitWindow(id: "gemini", label: "Gemini", usedFraction: used)],
                         fetchedAt: date, accountBinding: email.lowercased())
    }

    @Test func distinctAccountsDeduplicateAndKeepTheirOwnUsage() {
        let accounts = AntigravityAccounts()
        let a = snapshot("a@example.com", 0.2)
        _ = accounts.accept(a)
        _ = accounts.accept(snapshot("b@example.com", 0.8))
        _ = accounts.accept(a)
        var wrong = snapshot("a@example.com", 1)
        wrong.accountBinding = "b@example.com"
        _ = accounts.accept(wrong)
        #expect(accounts.visible.count == 2)
        #expect(accounts.status(for: "a@example.com").snapshot?.headline?.usedFraction == 0.2)
        #expect(accounts.status(for: "b@example.com").snapshot?.headline?.usedFraction == 0.8)
    }

    @Test func theRingInitiallyShowsTheFirstAccountInsteadOfAnotherAccountsMaximum() async {
        let name = "agy-selection-before-\(UUID())", defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = Preferences(defaults: defaults)
        preferences.usageAccessProviders = [.antigravity]
        let store = UsageStore(providers: [AccountStub(script: AccountScript([
            snapshot("first@example.com", 0.27), snapshot("second@example.com", 1)
        ]))])
        store.refresh(.antigravity)
        await store.refreshTask(for: .antigravity)?.value
        let model = NotchViewModel(preferences: preferences, store: store)
        #expect(model.status(for: .antigravity).snapshot?.accountBinding == "first@example.com")
        #expect(model.status(for: .antigravity).snapshot?.headline?.usedFraction == 0.27)
    }

    @Test func selectionAndNamesPersistWithoutChangingAccountIdentity() async {
        let name = "agy-selection-\(UUID())", defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = Preferences(defaults: defaults)
        preferences.usageAccessProviders = [.antigravity]
        let store = UsageStore(providers: [AccountStub(script: AccountScript([
            snapshot("a@example.com", 0.27), snapshot("b@example.com", 1)
        ]))])
        store.refresh(.antigravity)
        await store.refreshTask(for: .antigravity)?.value
        let model = NotchViewModel(preferences: preferences, store: store)
        #expect(model.cells == [.provider(.antigravity)])
        #expect(model.status(for: .antigravity).snapshot?.headline?.usedFraction == 0.27)
        model.selectedAntigravityAccountKey = "b@example.com"
        #expect(model.status(for: .antigravity).snapshot?.headline?.usedFraction == 1)
        model.selectedAntigravityAccountKey = "a@example.com"
        #expect(model.status(for: .antigravity).snapshot?.headline?.usedFraction == 0.27)

        let accounts = AntigravityAccounts(defaults: defaults)
        _ = accounts.accept(snapshot("a@example.com", 0.27))
        _ = accounts.accept(snapshot("b@example.com", 1))
        #expect(accounts.rename("b@example.com", to: "  Personal  "))
        #expect(!accounts.rename("b@example.com", to: "bad\nname"))
        #expect(!accounts.rename("b@example.com", to: String(repeating: "a", count: 129)))
        accounts.select("b@example.com")
        _ = accounts.accept(snapshot("b@example.com", 0.95))
        let restored = AntigravityAccounts(defaults: defaults)
        #expect(restored.selected?.displayName == "Personal")
        #expect(restored.selected?.label == "b@example.com")
        #expect(restored.selected?.status.snapshot?.accountBinding == "b@example.com")
        #expect(restored.selected?.status.snapshot?.headline?.usedFraction == 0.95)
        restored.setHidden("b@example.com", true)
        #expect(restored.selected?.id == "a@example.com")
        restored.setHidden("b@example.com", false)
        #expect(restored.selected?.id == "a@example.com")
        restored.select("b@example.com")
        restored.remove("b@example.com")
        #expect(restored.selected?.id == "a@example.com")
        restored.clear()
        #expect(restored.selected == nil)
    }

    @Test func notificationTemporarilyShowsItsAccountAndManualSelectionWins() async {
        let name = "agy-notification-selection-\(UUID())", defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = Preferences(defaults: defaults)
        preferences.usageAccessProviders = [.antigravity]
        let store = UsageStore(providers: [AccountStub(script: AccountScript([
            snapshot("a@example.com", 0.27), snapshot("b@example.com", 1)
        ]))])
        store.refresh(.antigravity)
        await store.refreshTask(for: .antigravity)?.value
        let model = NotchViewModel(preferences: preferences, store: store)
        model.handleLimitEvents([LimitEvent(provider: .antigravity, windowID: "gemini", kind: .exhausted, accountKey: "b@example.com")])
        #expect(model.isNotifying)
        #expect(model.selectedAntigravityAccountKey == "b@example.com")
        #expect(model.status(for: .antigravity).snapshot?.headline?.usedFraction == 1)
        #expect(store.antigravityAccounts.selected?.id == "a@example.com")
        model.selectedAntigravityAccountKey = "a@example.com"
        #expect(!model.isNotifying)
        #expect(model.status(for: .antigravity).snapshot?.headline?.usedFraction == 0.27)
    }

    @Test func persistenceRestoresDatedAccountsWithoutFalseTransitions() throws {
        let name = "agy-multi-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let original = AntigravityAccounts(defaults: defaults)
        let date = Date().addingTimeInterval(-3600)
        _ = original.accept(snapshot("a@example.com", 0.2, at: date))
        _ = original.accept(snapshot("b@example.com", 0.8, at: date))
        original.setHidden("b@example.com", true)
        let restored = AntigravityAccounts(defaults: defaults)
        #expect(restored.visible.map(\.id) == ["a@example.com"])
        #expect(restored.status(for: "a@example.com").isStale)
        #expect(restored.status(for: "a@example.com").snapshot?.fetchedAt == date)
        #expect(restored.accept(snapshot("a@example.com", 1)).isEmpty)
        #expect(!restored.status(for: "a@example.com").isStale)
        #expect(restored.accounts.map(\.number) == original.accounts.map(\.number))
        let bytes = try #require(defaults.data(forKey: AntigravityAccounts.savedKey))
        #expect(!String(decoding: bytes, as: UTF8.self).contains("accountBinding"))
    }

    @Test func removalDoesNotReturnUntilExplicitFindAccounts() {
        let accounts = AntigravityAccounts()
        _ = accounts.accept(snapshot("a@example.com", 0.2))
        accounts.remove("a@example.com")
        let epoch = accounts.generation(for: "a@example.com")
        _ = accounts.accept(snapshot("a@example.com", 0.4))
        #expect(accounts.visible.isEmpty)
        accounts.readdRemoved()
        #expect(accounts.generation(for: "a@example.com") > epoch)
        _ = accounts.accept(snapshot("a@example.com", 0.6))
        #expect(accounts.visible.count == 1)
    }

    @Test func olderResultsCannotOverwriteARecentReading() {
        let accounts = AntigravityAccounts()
        _ = accounts.accept(snapshot("a@example.com", 0.6))
        _ = accounts.accept(snapshot("a@example.com", 0.1, at: Date().addingTimeInterval(-100)))
        #expect(accounts.visible.first?.status.snapshot?.headline?.usedFraction == 0.6)
    }

    @Test func offlineAccountDoesNotDimTheOtherAndClickTargetsOnlyItsAccount() async {
        let script = AccountScript([snapshot("a@example.com", 0.2), snapshot("b@example.com", 0.8)])
        let store = UsageStore(providers: [AccountStub(script: script)])
        store.refresh(.antigravity)
        await store.refreshTask(for: .antigravity)?.value
        await script.set([snapshot("b@example.com", 0.7)])
        store.refresh(.antigravity)
        await store.refreshTask(for: .antigravity)?.value
        #expect(store.antigravityAccounts.status(for: "a@example.com").isStale)
        #expect(!store.antigravityAccounts.status(for: "b@example.com").isStale)
        store.refreshAccount("b@example.com")
        await store.accountRefreshTask(for: "b@example.com")?.value
        #expect(await script.lastTarget() == "b@example.com")
        #expect(store.antigravityAccounts.status(for: "a@example.com").isStale)
    }

    @Test func revocationDropsLateResultsAndClearsSavedAccounts() async {
        let script = AccountScript([snapshot("a@example.com", 0.2)])
        let store = UsageStore(providers: [AccountStub(script: script)])
        await script.hold()
        store.refresh(.antigravity)
        let task = store.refreshTask(for: .antigravity)
        await waitForRead(script)
        store.setEnabledProviders([])
        await script.release()
        await task?.value
        #expect(store.antigravityAccounts.accounts.isEmpty)
        #expect(store.status(for: .antigravity) == .failed(UsageStore.disconnectedStatus))
    }

    @Test func removeAndReaddRejectsARequestFromTheOldGeneration() async {
        let script = AccountScript([snapshot("a@example.com", 0.2)])
        let store = UsageStore(providers: [AccountStub(script: script)])
        store.refresh(.antigravity)
        await store.refreshTask(for: .antigravity)?.value
        await script.hold()
        store.refreshAccount("a@example.com")
        let task = store.accountRefreshTask(for: "a@example.com")
        await waitForRead(script)
        store.removeAccount("a@example.com")
        store.antigravityAccounts.readdRemoved()
        await script.release()
        await task?.value
        #expect(store.antigravityAccounts.status(for: "a@example.com").snapshot == nil)
    }

    @Test func emptyPermissionSetNeverReadsAccounts() async {
        let script = AccountScript([snapshot("a@example.com", 0.2)])
        let store = UsageStore(providers: [AccountStub(script: script)], enabledProviders: [])
        store.refresh(.antigravity)
        store.refreshAccount("a@example.com")
        #expect(await script.count() == 0)
        #expect(store.antigravityAccounts.accounts.isEmpty)
    }

    @Test func explicitDiscoveryReportsResultsAndPreventsRepeatedClicks() async {
        let script = AccountScript([snapshot("a@example.com", 0.2)])
        let store = UsageStore(providers: [AccountStub(script: script)])
        await script.hold()
        store.findAntigravityAccounts()
        await waitForRead(script)
        #expect(!store.canFindAntigravityAccounts)
        #expect(store.refreshing.contains(.antigravity))
        #expect(store.antigravityDiscoveryCount == nil)
        store.findAntigravityAccounts()
        #expect(await script.count() == 1)
        await script.release()
        await store.refreshTask(for: .antigravity)?.value
        #expect(store.canFindAntigravityAccounts)
        #expect(store.antigravityDiscoveryCount == 1)

        await script.set([])
        store.findAntigravityAccounts()
        await store.refreshTask(for: .antigravity)?.value
        #expect(store.antigravityDiscoveryCount == 0)
        #expect(store.antigravityAccounts.visible.count == 1)
        #expect(store.antigravityAccounts.visible.first?.status.isStale == true)
        store.setEnabledProviders([])
        #expect(store.antigravityDiscoveryCount == nil)
        #expect(!store.canFindAntigravityAccounts)
    }

    @Test func notificationsNameTheCorrectAccount() {
        let accounts = AntigravityAccounts()
        _ = accounts.accept(snapshot("a@example.com", 0.2))
        _ = accounts.accept(snapshot("b@example.com", 0.2))
        let events = accounts.accept(snapshot("b@example.com", 1))
        #expect(events.count == 1)
        #expect(events.first?.source == .antigravityAccount("b@example.com"))
    }

    @Test func twoAccountsShareOneIconAndOverviewOnEveryEdge() async throws {
        for edge in NotchEdge.allCases {
            let name = "agy-routing-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: name)!
            defer { defaults.removePersistentDomain(forName: name) }
            let preferences = Preferences(defaults: defaults)
            preferences.usageAccessProviders = [.antigravity]
            preferences.notchVisibility = .alwaysShow
            preferences.notchEdge = edge
            let script = AccountScript([snapshot("a@example.com", 0.2), snapshot("b@example.com", 0.8)])
            let store = UsageStore(providers: [AccountStub(script: script)])
            store.refresh(.antigravity)
            await store.refreshTask(for: .antigravity)?.value
            let model = NotchViewModel(preferences: preferences, store: store)
            #expect(model.cells == [.provider(.antigravity)])
            #expect(model.antigravityOverviewAccounts.map(\.id) == ["a@example.com", "b@example.com"])
            let panel = NotchPanel(contentRect: NSRect(origin: NSPoint(x: 40, y: 40), size: model.panelSize))
            panel.level = .normal
            let host = NSHostingView(rootView: NotchRootView(model: model))
            host.sizingOptions = []
            host.frame = NSRect(origin: .zero, size: model.panelSize)
            panel.contentView = host
            panel.orderFrontRegardless()
            defer { panel.orderOut(nil); panel.close() }
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(150))
            for (index, source) in model.cells.enumerated() {
                let center = model.layout.ringCenter(index)
                model.pointerMoved(to: center)
                #expect(model.hoveredSource == source)
                #expect(model.status(for: source).snapshot?.accountBinding == "a@example.com")
                let before = model.cells.map { model.spins(for: $0) }
                let point = NSPoint(x: center.x, y: host.isFlipped ? center.y : host.bounds.height - center.y)
                let location = host.convert(point, to: nil)
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    let event = try #require(NSEvent.mouseEvent(with: type, location: location,
                        modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: panel.windowNumber, context: nil, eventNumber: index * 2,
                        clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
                    panel.sendEvent(event)
                }
                try await Task.sleep(for: .milliseconds(40))
                #expect(model.spins(for: source) == before[index] + 1)
                #expect(await script.lastTarget() == nil)
                model.refreshAntigravityAccount("a@example.com")
                await store.accountRefreshTask(for: "a@example.com")?.value
                #expect(await script.lastTarget() == "a@example.com")
                for other in model.cells.indices where other != index {
                    #expect(model.spins(for: model.cells[other]) == before[other])
                }
            }
        }
    }

    @Test func collectorReadsBothAccountsAndDeduplicatesSessions() async throws {
        let reads = CollectorReads(emails: [1234: "a@example.com", 2234: "b@example.com"])
        let sink = SnapshotSink()
        let provider = AntigravityProvider(discovery: collectorDiscovery()) { endpoint, method in
            await reads.response(port: endpoint.port, method: method)
        }
        try await provider.fetchAccounts(matching: nil) { await sink.add($0) }
        #expect(await sink.keys() == ["a@example.com", "b@example.com"])
        let duplicates = CollectorReads(emails: [1234: "a@example.com", 2234: "a@example.com"])
        let duplicateSink = SnapshotSink()
        let duplicateProvider = AntigravityProvider(discovery: collectorDiscovery()) { endpoint, method in
            await duplicates.response(port: endpoint.port, method: method)
        }
        try await duplicateProvider.fetchAccounts(matching: nil) { await duplicateSink.add($0) }
        #expect(await duplicateSink.keys() == ["a@example.com"])
    }

    @Test func collectorRejectsAccountSwitchAndTargetsOnlyRequestedQuota() async throws {
        let reads = CollectorReads(emails: [1234: "a@example.com", 2234: "b@example.com"], switchPort: 1234)
        let sink = SnapshotSink()
        let provider = AntigravityProvider(discovery: collectorDiscovery()) { endpoint, method in
            await reads.response(port: endpoint.port, method: method)
        }
        try await provider.fetchAccounts(matching: nil) { await sink.add($0) }
        #expect(await sink.keys() == ["b@example.com"])
        let targetReads = CollectorReads(emails: [1234: "a@example.com", 2234: "b@example.com"])
        let targetProvider = AntigravityProvider(discovery: collectorDiscovery()) { endpoint, method in
            await targetReads.response(port: endpoint.port, method: method)
        }
        let targetSink = SnapshotSink()
        try await targetProvider.fetchAccounts(matching: "b@example.com") { await targetSink.add($0) }
        #expect(await targetReads.quotaPorts() == [2234])
        #expect(await targetSink.keys() == ["b@example.com"])
    }

    @Test func collectorPublishesFastAccountBeforeSlowAccountCompletes() async throws {
        let reads = CollectorReads(emails: [1234: "a@example.com", 2234: "b@example.com"], slowPort: 1234)
        let sink = SnapshotSink()
        let provider = AntigravityProvider(discovery: collectorDiscovery()) { endpoint, method in
            await reads.response(port: endpoint.port, method: method)
        }
        let task = Task { try await provider.fetchAccounts(matching: nil) { await sink.add($0) } }
        for _ in 0..<100 {
            if await sink.keys() == ["b@example.com"], await reads.isWaiting() { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await sink.keys() == ["b@example.com"])
        await reads.release()
        try await task.value
        #expect(await sink.keys() == ["a@example.com", "b@example.com"])
    }

    @Test func renderTwoAccountsInOneOverview() async throws {
        let name = "agy-render-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = Preferences(defaults: defaults)
        preferences.usageAccessProviders = [.antigravity]
        preferences.notchVisibility = .alwaysShow
        var first = snapshot("personal@example.com", 0.2)
        var second = snapshot("second@example.com", 0.8)
        func windows(_ fraction: Double) -> [LimitWindow] {
            ["Gemini session", "Gemini weekly", "Claude + GPT session", "Claude + GPT weekly"].enumerated().map { index, label in
                LimitWindow(id: "window-\(index)", label: label, usedFraction: fraction,
                            resetsAt: Date().addingTimeInterval(3600), span: index.isMultiple(of: 2) ? .session : .weekly,
                            pool: index < 2 ? nil : "3p")
            }
        }
        first.windows = windows(0.2); second.windows = windows(0.8)
        let script = AccountScript([first, second])
        let store = UsageStore(providers: [AccountStub(script: script)])
        store.refresh(.antigravity)
        await store.refreshTask(for: .antigravity)?.value
        let model = NotchViewModel(preferences: preferences, store: store)
        for edge in NotchEdge.allCases {
            preferences.notchEdge = edge
            for account in model.antigravityOverviewAccounts {
                model.selectedAntigravityAccountKey = account.id
                let index = 0
                model.pointerMoved(to: model.layout.ringCenter(index))
                let card = TooltipCard(id: .antigravity, status: model.status(for: .antigravity),
                                       direction: model.layout.tooltipDirection, tailCenter: 100,
                                       accounts: model.antigravityOverviewAccounts,
                                       selectedAccountKey: Binding(get: { model.selectedAntigravityAccountKey },
                                                                   set: { model.selectedAntigravityAccountKey = $0 }))
                let host = NSHostingView(rootView: card)
                let size = host.fittingSize
                let panel = NSWindow(contentRect: NSRect(origin: NSPoint(x: 80, y: 80), size: size),
                                     styleMask: .borderless, backing: .buffered, defer: false)
                panel.isReleasedWhenClosed = false
                panel.contentView = host
                panel.orderFrontRegardless()
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(150))
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                #expect(size.width == NotchMetrics.tooltipWidth && size.height <= NotchMetrics.tooltipMaxHeight)
                if let directory = ProcessInfo.processInfo.environment["AGENTNOTCH_RENDER_DIR"] {
                    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
                    let url = URL(fileURLWithPath: directory).appendingPathComponent("agy-\(edge.rawValue)-account-\(account.number).png")
                    try #require(bitmap.representation(using: .png, properties: [:])).write(to: url)
                }
                panel.orderOut(nil); panel.close()
            }
        }
    }

    @Test func hiddenAccountsDoNotAffectTheSharedRingOrNotify() async {
        let name = "agy-shared-\(UUID())", defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = Preferences(defaults: defaults)
        preferences.usageAccessProviders = [.antigravity]
        preferences.notchVisibility = .alwaysShow
        let store = UsageStore(providers: [AccountStub(script: AccountScript([
            snapshot("a@example.com", 0.2), snapshot("b@example.com", 0.9)
        ]))])
        store.refresh(.antigravity)
        await store.refreshTask(for: .antigravity)?.value
        let model = NotchViewModel(preferences: preferences, store: store)
        let originalSize = model.panelSize
        store.antigravityAccounts.setHidden("b@example.com", true)
        #expect(model.cells == [.provider(.antigravity)])
        #expect(model.panelSize == originalSize)
        #expect(model.status(for: .antigravity).snapshot?.accountBinding == "a@example.com")
        model.handleLimitEvents([LimitEvent(provider: .antigravity, windowID: "gemini", kind: .exhausted, accountKey: "b@example.com")])
        #expect(!model.isNotifying)
        model.handleLimitEvents([LimitEvent(provider: .antigravity, windowID: "gemini", kind: .exhausted, accountKey: "a@example.com")])
        #expect(model.isNotifying)
        #expect(model.hoveredSource == .provider(.antigravity))
        #expect(model.hoveredIndex == 0)
    }

    private func collectorDiscovery() -> AntigravityDiscovery {
        let executable = "/Applications/Antigravity.app/Contents/Resources/language_server_macos_arm"
        var discovery = AntigravityDiscovery()
        discovery.isExecutable = { _ in true }
        discovery.files = { _ in [URL(fileURLWithPath: "/fake/hub_42.json"), URL(fileURLWithPath: "/fake/hub_43.json")] }
        discovery.read = { url in
            let first = url.lastPathComponent.contains("42")
            return Data("{\"pid\":\(first ? 42 : 43),\"httpsPort\":\(first ? 1234 : 2234),\"csrfToken\":\"synthetic\"}".utf8)
        }
        discovery.alive = { _ in true }
        discovery.run = { command, args in
            if command == "/bin/ps" {
                if args.contains("-x") { return "" }
                let pid = args.contains("42") ? 42 : 43
                return args.contains("pid=,comm=") ? "\(pid) \(executable)" : "\(pid) \(getuid()) \(executable)"
            }
            return "n127.0.0.1:\(args.contains("42") ? 1234 : 2234)"
        }
        return discovery
    }

    @Test func lateCleanupCannotEraseAReplacementAccountRequest() async {
        let script = AccountScript([snapshot("a@example.com", 0.2)])
        let store = UsageStore(providers: [AccountStub(script: script)])
        store.refresh(.antigravity)
        await store.refreshTask(for: .antigravity)?.value
        await script.hold()
        store.refreshAccount("a@example.com")
        let old = store.accountRefreshTask(for: "a@example.com")
        await waitForRead(script)
        store.removeAccount("a@example.com")
        store.antigravityAccounts.readdRemoved()
        store.refreshAccount("a@example.com")
        let replacement = store.accountRefreshTask(for: "a@example.com")
        for _ in 0..<100 {
            if await script.waitingCount() == 2 { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(await script.waitingCount() == 2)
        await script.releaseFirst()
        await old?.value
        #expect(store.accountRefreshTask(for: "a@example.com") != nil)
        #expect(store.refreshingAccounts.contains("a@example.com"))
        await script.release()
        await replacement?.value
        #expect(!store.antigravityAccounts.status(for: "a@example.com").isStale)
    }

    @Test func anOldBatchCannotDimAReaddedAccount() {
        let accounts = AntigravityAccounts()
        _ = accounts.accept(snapshot("a@example.com", 0.2))
        let generations = accounts.generations
        accounts.remove("a@example.com")
        accounts.readdRemoved()
        _ = accounts.accept(snapshot("a@example.com", 0.4))
        accounts.markUnavailable(generations: generations)
        #expect(!accounts.status(for: "a@example.com").isStale)
    }

    @Test func cancelledCollectionDoesNotPreventTheNextRefresh() async {
        let script = AccountScript([snapshot("a@example.com", 0.2)])
        let store = UsageStore(providers: [AccountStub(script: script)])
        await script.hold()
        store.refresh(.antigravity)
        let old = store.refreshTask(for: .antigravity)
        await waitForRead(script)
        old?.cancel()
        await script.release()
        await old?.value
        #expect(!store.isRefreshing)
        store.refresh(.antigravity)
        await store.refreshTask(for: .antigravity)?.value
        #expect(store.antigravityAccounts.visible.count == 1)
    }

    @Test func malformedSavedCircleNumberIsRejected() throws {
        let name = "agy-invalid-number-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let data = try JSONSerialization.data(withJSONObject: ["version": 1, "accounts": [
            ["key": "a@example.com", "number": Int.max, "label": "a@example.com", "hidden": false, "removed": false]
        ]])
        defaults.set(data, forKey: AntigravityAccounts.savedKey)
        let accounts = AntigravityAccounts(defaults: defaults)
        try #require(accounts.accounts.isEmpty)
        _ = accounts.accept(snapshot("b@example.com", 0.4))
        #expect(accounts.visible.first?.number == 1)
    }

    @Test func knownHTTPSHubDoesNotGainSamePortPlaintextFallback() async throws {
        let calls = TransportCalls()
        let sink = SnapshotSink()
        let provider = AntigravityProvider(discovery: collectorDiscovery()) { endpoint, _ in
            await calls.record(endpoint.plainHTTP)
            if !endpoint.plainHTTP { throw URLError(.serverCertificateUntrusted) }
            return Data("{}".utf8)
        }
        try await provider.fetchAccounts(matching: nil) { await sink.add($0) }
        #expect(await calls.plaintextCount() == 0)
        #expect(await sink.keys().isEmpty)
    }

    private func waitForRead(_ script: AccountScript) async {
        for _ in 0..<100 {
            if await script.isWaiting() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Expected the controlled account read to start")
    }
}

private actor AccountScript {
    var values: [ProviderSnapshot]
    var targets: [String?] = []
    var blocked = false
    var waiters: [CheckedContinuation<Void, Never>] = []
    init(_ values: [ProviderSnapshot]) { self.values = values }
    func set(_ values: [ProviderSnapshot]) { self.values = values }
    func hold() { blocked = true }
    func release() { blocked = false; let pending = waiters; waiters.removeAll(); for waiter in pending { waiter.resume() } }
    func releaseFirst() { if !waiters.isEmpty { waiters.removeFirst().resume() } }
    func waitingCount() -> Int { waiters.count }
    func isWaiting() -> Bool { !waiters.isEmpty }
    func lastTarget() -> String? { targets.last ?? nil }
    func count() -> Int { targets.count }
    func read(_ key: String?) async -> [ProviderSnapshot] {
        targets.append(key)
        if blocked { await withCheckedContinuation { waiters.append($0) } }
        return values.filter { key == nil || $0.accountBinding == key }
    }
}

private struct AccountStub: AntigravityAccountProvider {
    let id = ProviderID.antigravity
    let script: AccountScript
    func fetch() async throws -> ProviderSnapshot { fatalError("Multi-account route required") }
    func fetchAccounts(matching key: String?, receive: @escaping @Sendable (ProviderSnapshot) async -> Void) async throws {
        for snapshot in await script.read(key) { await receive(snapshot) }
    }
}

private actor SnapshotSink {
    var values: [ProviderSnapshot] = []
    func add(_ value: ProviderSnapshot) { values.append(value) }
    func keys() -> [String] { values.compactMap(\.accountBinding).sorted() }
}

private actor CollectorReads {
    let emails: [Int: String]
    let switchPort: Int?
    let slowPort: Int?
    var counts: [Int: Int] = [:]
    var summaries: [Int] = []
    var waiter: CheckedContinuation<Void, Never>?
    init(emails: [Int: String], switchPort: Int? = nil, slowPort: Int? = nil) {
        self.emails = emails; self.switchPort = switchPort; self.slowPort = slowPort
    }
    func release() { waiter?.resume(); waiter = nil }
    func isWaiting() -> Bool { waiter != nil }
    func quotaPorts() -> [Int] { summaries.sorted() }
    func response(port: Int, method: AntigravityEndpoint.Method) async -> Data {
        if method == .summary {
            summaries.append(port)
            if port == slowPort { await withCheckedContinuation { waiter = $0 } }
            return Data(AntigravityTests.liveSummary.utf8)
        }
        counts[port, default: 0] += 1
        let email = port == switchPort && counts[port, default: 0] > 1 ? "changed@example.com" : (emails[port] ?? "")
        return Data("{\"userStatus\":{\"email\":\"\(email)\",\"planName\":\"Pro\"}}".utf8)
    }
}

private actor TransportCalls {
    var values: [Bool] = []
    func record(_ plaintext: Bool) { values.append(plaintext) }
    func plaintextCount() -> Int { values.filter { $0 }.count }
}
