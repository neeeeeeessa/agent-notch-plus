import AppKit
import Observation

/// Actions shared by the status item, notch and settings.
struct MenuActions {
    var refreshAll: () -> Void
    var openSettings: () -> Void
    var checkForUpdates: () -> Void
    var canCheckForUpdates: () -> Bool
    var previewLimit: (LimitEvent.Kind) -> Void
    var previewClip: (PeekClip) -> Void
    var quit: () -> Void
}

/// Startup allow-list. Saved usage access is kept, including Claude and Codex. An empty default stays empty.
nonisolated enum UsageAccessStartup {
    nonisolated static func persistedAllowList(
        _ persisted: Set<ProviderID>,
        codexAuthFileReadable: Bool
    ) -> Set<ProviderID> {
        _ = codexAuthFileReadable
        return persisted
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var preferences: Preferences!
    private var store: UsageStore!
    private var notch: NotchWindowController!
    private var settings: SettingsWindowController!
    private var statusItem: StatusItemController!
    private var updater: AppUpdater!
    private var recorder: NotchRecorder?

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
        // Hosted offscreen tests need AppKit, but never need the notch window or live startup.
        if ProcessInfo.processInfo.environment["AGENTNOTCH_HEADLESS_TEST_HOST"] == "1" { return }
        #endif

        let preferences = Preferences()
        let codexAuthPath = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent(".codex/auth.json").path
        preferences.usageAccessProviders = UsageAccessStartup.persistedAllowList(
            preferences.usageAccessProviders,
            codexAuthFileReadable: FileManager.default.isReadableFile(atPath: codexAuthPath)
        )
        #if AGENTNOTCH_DEMO
        let store = UsageStore(providers: [
            DemoUsageProvider(id: .claude),
            DemoUsageProvider(id: .codex),
            DemoUsageProvider(id: .grokBuild),
            DemoUsageProvider(id: .antigravity),
        ])
        #else
        let store = UsageStore(
            providers: [
                ClaudeOAuthProvider(),
                CodexLocalProvider(),
                GrokBuildProvider(),
                AntigravityProvider(includeSignedInAccounts: true),
            ],
            enabledProviders: preferences.usageAccessProviders,
            savedReadings: .standard
        )
        #endif
        self.preferences = preferences
        self.store = store

        updater = AppUpdater(restorePresence: { [weak self] in
            self?.applyPresence()
        })

        settings = SettingsWindowController(
            preferences: preferences,
            store: store,
            checkForUpdates: { [weak self] in self?.updater.checkForUpdates() }
        )
        let model = NotchViewModel(preferences: preferences, store: store)
        notch = NotchWindowController(model: model)
        let actions = MenuActions(
            refreshAll: { store.refreshAll(manual: true) },
            openSettings: { [weak self] in self?.settings.show() },
            checkForUpdates: { [weak self] in self?.updater.checkForUpdates() },
            canCheckForUpdates: { [weak self] in self?.updater.canCheckForUpdates ?? false },
            previewLimit: { kind in model.previewLimitNotification(kind) },
            previewClip: { clip in model.previewClip(clip) },
            quit: { NSApp.terminate(nil) }
        )
        model.openSettings = actions.openSettings
        statusItem = StatusItemController(store: store, preferences: preferences, actions: actions)
        setupMainMenu()
        installCaptureDemoHook()

        applyPresence()
        observePresence()
        store.start()

        if preferences.isFirstLaunch {
            settings.show()
        }
        DispatchQueue.main.async { [weak self] in self?.askOpenAtLoginOnce() }
    }

    /// Asks once, new and existing installs alike. Opening at login is never switched on without a yes;
    /// the switch in Settings stays for later changes.
    private func askOpenAtLoginOnce() {
        #if !AGENTNOTCH_DEMO
        // A modal here would block the unit-test host before tests start.
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        guard preferences.needsOpenAtLoginQuestion else { return }
        preferences.markOpenAtLoginAsked()
        let alert = NSAlert()
        alert.messageText = "Open Agent Notch Plus when you log in?"
        alert.informativeText =
            "Your usage circles are ready as soon as you start your Mac. You can change this anytime in Settings."
        alert.addButton(withTitle: "Open at Login")
        alert.addButton(withTitle: "Not Now")
        NSApp.activate()
        if alert.runModal() == .alertFirstButtonReturn {
            preferences.opensAtLogin = true
        }
        #endif
    }

    /// Reopening from Finder or the Dock brings settings back, which matters when nothing else is on screen.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        settings?.show()
        return false
    }

    private func observePresence() {
        withObservationTracking {
            _ = preferences.appPresence
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.applyPresence()
                self?.observePresence()
            }
        }
    }

    private func applyPresence() {
        switch preferences.appPresence {
        case .dock:
            statusItem.hide()
            NSApp.setActivationPolicy(.regular)
        case .menuBar:
            statusItem.show()
            NSApp.setActivationPolicy(.accessory)
        case .hidden:
            statusItem.hide()
            NSApp.setActivationPolicy(.accessory)
        }
    }

    /// Accessory-policy apps (menu bar / hidden presence) have no automatic menu bar. Building a
    /// real main menu here means the app's name and a working Quit item appear whenever any of our
    /// windows (e.g. Settings) becomes key, and Cmd+Q resolves normally through the responder chain
    /// -- the standard pattern for LSUIElement apps that still need a reliable quit shortcut.
    private func setupMainMenu() {
        let appName = ProcessInfo.processInfo.processName
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenuItem.submenu = appMenu

        appMenu.addItem(
            withTitle: "About \(appName)",
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: ""
        )

        let preferencesItem = NSMenuItem(
            title: "Preferences…",
            action: #selector(showPreferences(_:)),
            keyEquivalent: ","
        )
        preferencesItem.target = self
        appMenu.addItem(preferencesItem)
        appMenu.addItem(.separator())

        let servicesItem = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        let servicesMenu = NSMenu()
        servicesItem.submenu = servicesMenu
        appMenu.addItem(servicesItem)
        NSApp.servicesMenu = servicesMenu
        appMenu.addItem(.separator())

        appMenu.addItem(
            withTitle: "Hide \(appName)",
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        )
        let hideOthersItem = NSMenuItem(
            title: "Hide Others",
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        )
        hideOthersItem.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthersItem)
        appMenu.addItem(
            withTitle: "Show All",
            action: #selector(NSApplication.unhideAllApplications(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())

        appMenu.addItem(
            withTitle: "Quit \(appName)",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )

        NSApp.mainMenu = mainMenu
    }

    @objc private func showPreferences(_ sender: Any?) {
        settings.show()
    }

    private func installCheckForUpdatesMenuItem() {
        let item = NSMenuItem(
            title: "Check for Updates…",
            action: #selector(checkForUpdatesMenu(_:)),
            keyEquivalent: ""
        )
        item.target = self
        item.isEnabled = false
        guard let appMenu = NSApp.mainMenu?.items.first?.submenu else { return }
        let index = min(1, appMenu.numberOfItems)
        appMenu.insertItem(item, at: index)
        if index + 1 <= appMenu.numberOfItems {
            appMenu.insertItem(.separator(), at: index + 1)
        }
    }

    private func installCaptureDemoHook() {
        let center = DistributedNotificationCenter.default()
        center.addObserver(
            forName: Notification.Name("io.github.neeeeeeessa.AgentNotchPlus.playDemo"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.notch.model.playCaptureDemo()
        }
        center.addObserver(
            forName: Notification.Name("io.github.neeeeeeessa.AgentNotchPlus.capturePose"),
            object: nil,
            queue: .main
        ) { [weak self] note in
            let pose = note.object as? String ?? "arc"
            if pose == "off" {
                self?.notch.model.unfreezeCapture()
            } else {
                self?.notch.model.freezeForCapture(orb: pose == "orb")
            }
        }
        center.addObserver(
            forName: Notification.Name("io.github.neeeeeeessa.AgentNotchPlus.previewLimit"),
            object: nil,
            queue: .main
        ) { [weak self] note in
            let kind: LimitEvent.Kind = (note.object as? String) == "reset" ? .reset : .exhausted
            self?.notch.model.previewLimitNotification(kind)
        }
        center.addObserver(
            forName: Notification.Name("io.github.neeeeeeessa.AgentNotchPlus.previewClip"),
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let raw = note.object as? String, let clip = PeekClip(rawValue: raw) else { return }
            self?.notch.model.previewClip(clip)
        }
        center.addObserver(
            forName: Notification.Name("io.github.neeeeeeessa.AgentNotchPlus.recordScenario"),
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self, let raw = note.object as? String,
                let scenario = NotchRecorder.Scenario(rawValue: raw),
                let path = note.userInfo?["directory"] as? String
            else { return }
            if recorder == nil { recorder = NotchRecorder(model: notch.model) }
            recorder?.record(scenario, into: URL(fileURLWithPath: path))
        }
    }

    @objc private func checkForUpdatesMenu(_ sender: Any?) {
        updater.checkForUpdates()
    }
}

#if AGENTNOTCH_DEMO
/// Fixed sample readings. Never reads credentials, local sessions, or the network.
internal nonisolated struct DemoUsageProvider: UsageProvider {
    var id: ProviderID

    func fetch() async throws -> ProviderSnapshot {
        let now = Date()
        switch id {
        case .claude:
            let weeklyReset = now.addingTimeInterval(4 * 24 * 60 * 60)
            return ProviderSnapshot(
                id: .claude,
                account: "Sample data",
                plan: nil,
                windows: [
                    LimitWindow(
                        id: "session",
                        label: "Current session",
                        usedFraction: 0.73,
                        resetsAt: now.addingTimeInterval(80 * 60),
                        span: .session
                    ),
                    LimitWindow(
                        id: "weekly",
                        label: "All models",
                        usedFraction: 0.42,
                        resetsAt: weeklyReset,
                        span: .weekly
                    ),
                    LimitWindow(
                        id: "weekly_sonnet",
                        label: "Sonnet",
                        usedFraction: 0.28,
                        resetsAt: weeklyReset,
                        span: .weekly,
                        pool: "sonnet"
                    ),
                ],
                sessions: [
                    AgentSession(
                        id: "sample",
                        name: "Sample session",
                        detail: "sample",
                        activity: .working,
                        startedAt: now.addingTimeInterval(-12 * 60)
                    )
                ],
                fetchedAt: now,
                resetCredits: ResetCredits(
                    availableCount: 2,
                    items: [
                        ResetCredit(id: "sample-5h", label: "5-hour reset", expiresAt: now.addingTimeInterval(3 * 24 * 60 * 60)),
                        ResetCredit(id: "sample-weekly", label: "Weekly reset", expiresAt: now.addingTimeInterval(12 * 24 * 60 * 60)),
                    ],
                    checkedAt: now.addingTimeInterval(-20 * 60)
                )
            )
        case .codex:
            return ProviderSnapshot(
                id: .codex,
                account: "Sample data",
                plan: nil,
                windows: [
                    LimitWindow(
                        id: "primary",
                        label: "Current session",
                        usedFraction: 0.21,
                        resetsAt: now.addingTimeInterval(4 * 60 * 60),
                        span: .session
                    ),
                    LimitWindow(
                        id: "secondary",
                        label: "Weekly limit",
                        usedFraction: 0.54,
                        resetsAt: now.addingTimeInterval(3 * 24 * 60 * 60),
                        span: .weekly
                    ),
                ],
                fetchedAt: now,
                resetCredits: ResetCredits(
                    availableCount: 1,
                    items: [ResetCredit(id: "sample-full", label: "Full reset", expiresAt: now.addingTimeInterval(20 * 24 * 60 * 60))]
                )
            )
        case .antigravity:
            return ProviderSnapshot(
                id: id, account: "Sample data", plan: "AI Pro",
                windows: [
                    LimitWindow(id: "gemini-session", label: "Gemini session", usedFraction: 0.35,
                                resetsAt: now.addingTimeInterval(7200), span: .session),
                    LimitWindow(id: "gemini-weekly", label: "Gemini weekly", usedFraction: 0.2,
                                resetsAt: now.addingTimeInterval(259200), span: .weekly),
                    LimitWindow(id: "3p-session", label: "Claude + GPT session", usedFraction: 0.48,
                                resetsAt: now.addingTimeInterval(10800), span: .session, pool: "3p"),
                    LimitWindow(id: "3p-weekly", label: "Claude + GPT weekly", usedFraction: 0.27,
                                resetsAt: now.addingTimeInterval(345600), span: .weekly, pool: "3p"),
                ],
                fetchedAt: now,
                resetCredits: ResetCredits(
                    availableCount: 3,
                    items: [
                        ResetCredit(id: "sample-full-a", label: "Full reset", expiresAt: now.addingTimeInterval(9 * 24 * 60 * 60), count: 2),
                        ResetCredit(id: "sample-full-b", label: "Full reset", expiresAt: now.addingTimeInterval(25 * 24 * 60 * 60)),
                    ]
                )
            )
        case .grokBuild:
            return ProviderSnapshot(
                id: .grokBuild,
                account: "Sample data",
                plan: nil,
                windows: [
                    LimitWindow(
                        id: "credits",
                        label: "Weekly allowance",
                        usedFraction: 0.55,
                        resetsAt: now.addingTimeInterval(3 * 24 * 60 * 60)
                    ),
                ],
                fetchedAt: now,
                grokBilling: GrokBilling(
                    products: [
                        UsageShare(id: "GrokBuild", label: "Grok Build", percentOfAllowance: 30),
                        UsageShare(id: "GrokBot", label: "Grok Bot", percentOfAllowance: 15),
                        UsageShare(id: "Cursor", label: "Cursor", percentOfAllowance: 10),
                    ],
                    periodIsWeekly: true,
                    periodStart: now.addingTimeInterval(-4 * 24 * 60 * 60),
                    periodEnd: now.addingTimeInterval(3 * 24 * 60 * 60),
                    isUnifiedBilling: true,
                    prepaidBalanceCents: nil,
                    topUpMethod: nil
                )
            )
        }
    }
}
#endif
