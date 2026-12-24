import AppKit
import SwiftUI

final class LogWindowState: ObservableObject {
    @Published var selectedTab: String = "__app__"
}

class LogWindowController: NSObject, NSWindowDelegate {
    static let shared = LogWindowController()

    private var window: NSWindow?
    private var supervisor: ProcessSupervisor?
    private let state = LogWindowState()

    func show(supervisor: ProcessSupervisor, tab: String? = nil) {
        self.supervisor = supervisor
        if let tab = tab {
            state.selectedTab = tab
        }

        NSApp.setActivationPolicy(.regular)

        if let window = window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let logView = LogWindowView(supervisor: supervisor, state: state)
        let hostingView = NSHostingView(rootView: logView)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Process Logs"
        window.contentView = hostingView
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.setFrameAutosaveName("LogWindow")
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        self.window = window
    }

    func windowWillClose(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }
}
