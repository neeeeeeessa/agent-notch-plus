import AppKit
import SwiftUI
import Testing
@testable import AgentNotch

@MainActor
struct ProviderSettingsRenderTests {
    private struct SampleProvider: UsageProvider {
        let id: ProviderID
        func fetch() async throws -> ProviderSnapshot {
            ProviderSnapshot(id: id, account: "alex@example.com", plan: id == .grokBuild ? "SuperGrok" : "Pro",
                             windows: [LimitWindow(id: "session", label: "Session", usedFraction: 0.27)],
                             fetchedAt: Date())
        }
    }

    @Test func renderSharedSettingsWithoutReadingRealAccounts() async throws {
        let destination = try #require(ProcessInfo.processInfo.environment["AGENTNOTCH_RENDER_DIR"])
        try FileManager.default.createDirectory(atPath: destination, withIntermediateDirectories: true)
        for enabled in [true, false] {
            let name = "provider-settings-preview-\(UUID())"
            let defaults = try #require(UserDefaults(suiteName: name))
            defer { defaults.removePersistentDomain(forName: name) }
            let preferences = Preferences(defaults: defaults)
            if enabled { preferences.usageAccessProviders = Set(ProviderID.allCases) }
            let store = UsageStore(providers: ProviderID.allCases.map { SampleProvider(id: $0) },
                                   enabledProviders: enabled ? Set(ProviderID.allCases) : [])
            if enabled {
                for id in ProviderID.allCases {
                    store.refresh(id)
                    await store.refreshTask(for: id)?.value
                }
                for (email, label) in [("personal@example.com", "Personal"), ("second@example.com", "Secondary")] {
                    _ = store.antigravityAccounts.accept(ProviderSnapshot(
                        id: .antigravity, account: email, plan: "Pro",
                        windows: [LimitWindow(id: "session", label: "Gemini session", usedFraction: 0.27)],
                        fetchedAt: Date(), accountBinding: email))
                    #expect(store.antigravityAccounts.rename(email, to: label))
                }
            }
            let host = NSHostingView(rootView: SettingsView(preferences: preferences, store: store)
                .frame(height: enabled ? 1020 : 780)
                .environment(\.colorScheme, .light).environment(\.controlActiveState, .key))
            let size = host.fittingSize
            let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: 80, y: 80), size: size),
                                  styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            NSApplication.shared.activate()
            window.makeKeyAndOrderFront(nil)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(150))
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try #require(bitmap.representation(using: .png, properties: [:])).write(
                to: URL(fileURLWithPath: destination).appendingPathComponent(enabled ? "providers-enabled.png" : "providers-disabled.png"))
            #expect(size.width == 460)
            #expect(store.antigravityAccounts.visible.count == (enabled ? 2 : 0))
            window.orderOut(nil); window.close()
        }
    }
}
