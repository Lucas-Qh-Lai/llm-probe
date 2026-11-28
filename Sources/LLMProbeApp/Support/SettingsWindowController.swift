import AppKit
import SwiftUI
import LLMProbeCore

/// The Settings window (⌘,).
@MainActor
final class SettingsWindowController {
    static let shared = SettingsWindowController()

    /// Fixed content size so the grouped Form inside TabView avoids AppKit's
    /// animated-window-size layout loop while giving the bottom section ample breathing room.
    static let contentSize = NSSize(width: 480, height: 460)

    private var window: NSWindow?

    func show() {
        if window == nil { window = makeWindow() }
        window?.title = L10n.t("设置", "Settings")
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    private func makeWindow() -> NSWindow {
        let host = NSHostingController(rootView: SettingsView().environmentObject(AppModel.shared))
        host.sizingOptions = []

        let window = NSWindow(contentViewController: host)
        window.title = L10n.t("设置", "Settings")
        window.styleMask = [.titled, .closable]
        window.setContentSize(Self.contentSize)
        window.isReleasedWhenClosed = false
        window.center()
        return window
    }
}
