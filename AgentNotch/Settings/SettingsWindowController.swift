import AppKit
import SwiftUI

/// Single settings window, created on first use and reused afterwards.
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private let preferences: Preferences
    private let store: UsageStore
    private let checkForUpdates: () -> Void
    private var window: NSWindow?
    private let loginCoordinator = AccountLoginCoordinator()

    init(
        preferences: Preferences,
        store: UsageStore,
        checkForUpdates: @escaping () -> Void
    ) {
        self.preferences = preferences
        self.store = store
        self.checkForUpdates = checkForUpdates
    }

    func show() {
        let window = self.window ?? makeWindow()
        self.window = window
        NSApp.activate()
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        loginCoordinator.cancelAll()
    }

    private func makeWindow() -> NSWindow {
        let hosting = NSHostingController(
            rootView: SettingsView(
                preferences: preferences,
                store: store,
                checkForUpdates: checkForUpdates,
                loginCoordinator: loginCoordinator
            ))
        let window = NSWindow(contentViewController: hosting)
        window.delegate = self
        window.title = "Agent Notch Plus Settings"
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.isMovableByWindowBackground = true
        let fitted = hosting.view.fittingSize
        window.setContentSize(fitted)
        let margin: CGFloat = 48
        if let visible = (window.screen ?? NSScreen.main)?.visibleFrame,
            window.frame.height > visible.height - margin
        {
            let chrome = window.frame.height - fitted.height
            let contentHeight = max(320, visible.height - margin - chrome)
            window.setContentSize(NSSize(width: fitted.width, height: contentHeight))
        }
        return window
    }
}
