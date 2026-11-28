import AppKit
import SwiftUI

/// The panes of the settings window, in toolbar order.
enum SettingsPane: Int, CaseIterable {
    case general
    case lid
    case agents
    case power
    case network

    var title: String {
        switch self {
        case .general: "General"
        case .lid: "Lid Close"
        case .agents: "Agent Apps"
        case .power: "Power"
        case .network: "Network"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .lid: "laptopcomputer"
        case .agents: "app.badge.checkmark"
        case .power: "battery.75percent"
        case .network: "wifi"
        }
    }
}

/// The settings window, owned by AppKit instead of SwiftUI's `Settings` scene.
///
/// `LSUIElement` apps have no app menu and, most of the time, no key window.
/// `NSApp.sendAction(Selector(("showSettingsWindow:")))` walks the responder
/// chain looking for whoever SwiftUI registered for that action and finds
/// nobody, so the scene never opens. (Quit works from the same menu because
/// `NSApplication.terminate` needs no responder chain at all.) Holding the
/// window ourselves removes the private selector and the guesswork.
///
/// A standard toolbar-tab preferences window, one hosting controller per
/// pane. Closing it releases the window and every SwiftUI view in it, along
/// with their workspace observers, so a closed Settings costs nothing while
/// a session runs. Reopening builds it again on the pane last shown.
@MainActor
final class SettingsWindow: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var tabs: NSTabViewController?
    private var lastPane: SettingsPane = .general
    private let content: (SettingsPane) -> AnyView

    init(content: @escaping (SettingsPane) -> AnyView) {
        self.content = content
    }

    /// Bring the window up, creating it if it is not open. An accessory app
    /// has to activate itself first or the window opens behind whatever is
    /// in front.
    func show() {
        let window = window ?? make()
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        if !window.isVisible {
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
    }

    private func make() -> NSWindow {
        let tabs = NSTabViewController()
        tabs.tabStyle = .toolbar
        for pane in SettingsPane.allCases {
            let host = NSHostingController(rootView: content(pane))
            // The tab controller sizes the window to each pane's content
            // as it switches.
            host.sizingOptions = [.preferredContentSize]
            host.title = pane.title
            let item = NSTabViewItem(viewController: host)
            item.label = pane.title
            item.image = NSImage(systemSymbolName: pane.symbol, accessibilityDescription: pane.title)
            tabs.addTabViewItem(item)
        }
        tabs.selectedTabViewItemIndex = lastPane.rawValue
        self.tabs = tabs

        let window = NSWindow(contentViewController: tabs)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.toolbarStyle = .preference
        // This object drops its reference on close, which is what frees
        // the window; AppKit must not release it a second time.
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.delegate = self
        return window
    }

    func windowWillClose(_ notification: Notification) {
        if let index = tabs?.selectedTabViewItemIndex, let pane = SettingsPane(rawValue: index) {
            lastPane = pane
        }
        let closing = window
        window = nil
        tabs = nil
        closing?.delegate = nil
        // Let AppKit finish closing before the content goes; the window
        // itself is freed when this block lets go of it.
        DispatchQueue.main.async {
            closing?.contentViewController = nil
        }
    }
}
